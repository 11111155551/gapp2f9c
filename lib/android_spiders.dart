import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';
import 'diary_service.dart';
import 'models.dart';
import 'python_spider_host.dart';
import 'source_modules.dart';
import 'web_sniff.dart';

/// Python 爬虫站点服务（FongMi .py）。
///
/// JS（type3）与 type4 站点全端走 Go 核心内置 JS 引擎；.py Python
/// 爬虫安卓经 MethodChannel `com.guoapp/spider` 交壳内 Chaquopy、
/// PC（Windows/macOS/Linux）交内置离线 Python 子进程宿主、
/// iOS/iPad 经内嵌 CPython 宿主走同名 MethodChannel。Java jar（csp_）爬虫
/// 已不支持，导入时明确报错跳过。本服务负责下载 .py 脚本、
/// 持久化站点记录与五入口分发。引擎全部随包内置，不再下载
/// 运行时模块。
///
/// 通道契约（与安卓侧约定，勿单方改）：
/// - method `validate`：args 与 `call` 相同（method/args 可空），
///   原生侧加载脚本并 init(ext) 成功即返回任意值，失败抛
///   PlatformException（message 为可读原因）。
/// - method `call`：args 为 {kind, siteId, scriptPath,
///   ext, method, args}，返回 JSON 字符串（爬虫原始
///   返回值序列化）；method 取 homeContent/homeVideoContent/
///   categoryContent/detailContent/searchContent/playerContent，
///   args 分别为 [true]/[]/[tid, pg, true, extendMap]/[[id]]/
///   [key, false, pg]/[flag, id, []]。ext 为 JSON 字符串透传
///   （配置 ext 是字符串原样、是对象序列化），与 FongMi init 一致。
class AndroidSpiderFailure implements Exception {
  const AndroidSpiderFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

const androidSpiderChannelName = 'com.guoapp/spider';
const androidSpiderTokenPrefix = 'android-spider:';
const androidSpiderPythonRuntime = 'catvod-python';

/// 脚本 / 封面大小上限，防配置塞超大文件撑爆存储与内存。
const androidSpiderScriptMaxBytes = 4 << 20;
const androidSpiderCoverMaxBytes = 8 << 20;

/// 接口导入 UA 轮换表（与 Go 核心 catvodUserAgents 对齐）：饭太硬/摸鱼/
/// 爸爸等接口只对影视类客户端下发配置，FongMi/TVBox 基于 OkHttp，
/// 默认 UA 为 okhttp/x.y.z，服务端多以此识别。依次尝试老 TVBox 的
/// OkHttp 3.12.11（首选）、新版 OkHttp、旧版 OkHttp、Dalvik、浏览器 UA。
const androidSpiderUserAgents = [
  'okhttp/3.12.11',
  'okhttp/4.12.0',
  'okhttp/3.12.13',
  'Dalvik/2.1.0 (Linux; U; Android 13; TV Build/TQ3A.230901.001)',
  'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
];

/// 把接口返回体还原成配置 JSON 文本：明文 JSON、整段 base64、
/// 图片尾部拼接 base64（饭太硬式伪装）。无法识别返回 null。
/// 与 Go 核心 decodeCatvodConfig 行为对齐。
String? decodeAndroidSpiderConfig(List<int> bytes) {
  String? parse(String text) {
    for (final candidate in [
      text,
      // 参考服务器 FixJson：去掉整行 // 注释再试。
      text
          .split('\n')
          .where((line) => !line.trimLeft().startsWith('//'))
          .join('\n'),
    ]) {
      try {
        final decoded = jsonDecode(candidate);
        if (decoded is Map &&
            decoded['sites'] is List &&
            (decoded['sites'] as List).isNotEmpty) {
          return candidate;
        }
      } catch (_) {}
    }
    return null;
  }

  final text = utf8.decode(bytes, allowMalformed: true).trim();
  final direct = parse(text);
  if (direct != null) return direct;
  final brace = text.indexOf('{');
  if (brace > 0) {
    final sliced = parse(text.substring(brace));
    if (sliced != null) return sliced;
  }
  final decrypted = decryptAndroidSpider2423(text);
  if (decrypted != null) {
    final restored = decodeAndroidSpiderConfig(utf8.encode(decrypted));
    if (restored != null) return restored;
  }
  String? longest;
  for (final match in RegExp(
    r'[A-Za-z0-9+/=_-]{200,}',
  ).allMatches(String.fromCharCodes(bytes.map((b) => b < 128 ? b : 32)))) {
    final run = match.group(0)!;
    if (longest == null || run.length > longest.length) longest = run;
  }
  if (longest == null) return null;
  var normalized = longest.replaceAll('-', '+').replaceAll('_', '/');
  final remainder = normalized.length % 4;
  if (remainder != 0) normalized += '=' * (4 - remainder);
  try {
    return parse(utf8.decode(base64Decode(normalized)).trim());
  } catch (_) {
    return null;
  }
}

/// 中文 URL 逐段编码：路径/查询逐段 percent-encode，已编码 %XX
/// 原样保留防双重编码。
String normalizeAndroidSpiderUrl(String url) {
  final uri = Uri.tryParse(url.replaceAll(RegExp(r'\s+'), ''));
  if (uri == null || uri.host.isEmpty) return url;
  String escape(String segment) {
    final buffer = StringBuffer();
    final bytes = utf8.encode(segment);
    for (var i = 0; i < bytes.length; i++) {
      final byte = bytes[i];
      if (byte == 0x25 &&
          i + 2 < bytes.length &&
          _isHexByte(bytes[i + 1]) &&
          _isHexByte(bytes[i + 2])) {
        buffer.write(String.fromCharCodes(bytes.sublist(i, i + 3)));
        i += 2;
      } else if (byte < 128) {
        buffer.writeCharCode(byte);
      } else {
        buffer.write(
          '%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}',
        );
      }
    }
    return buffer.toString();
  }

  final path = uri.pathSegments.map(escape).join('/');
  final query = uri.hasQuery ? '?${escape(uri.query)}' : '';
  final fragment = uri.hasFragment ? '#${escape(uri.fragment)}' : '';
  return '${uri.scheme}://${uri.authority}/$path$query$fragment';
}

bool _isHexByte(int byte) =>
    byte >= 0x30 && byte <= 0x39 ||
    byte >= 0x61 && byte <= 0x66 ||
    byte >= 0x41 && byte <= 0x46;

/// AES 型 TVBox 配置还原（2423/2324 前缀，自写实现）：可选
/// "[8位]**"+base64 外层；2423..2324 间为密钥 hex，2324 后密文
/// hex，末尾 26 位 hex 为 IV；密钥/IV 不足 16 字节以 '0' 右补。
/// AES-128-CBC + PKCS7。不是该格式返回 null。
String? decryptAndroidSpider2423(String raw) {
  var text = raw.replaceAll('\n', '');
  final bs = RegExp(r'[A-Za-z0-9]{8}\*\*(.*)').firstMatch(text);
  if (bs != null) {
    try {
      text = utf8.decode(base64Decode(bs.group(1)!.trim()));
    } catch (_) {}
  }
  text = text.trim();
  if (!text.startsWith('2423')) return null;
  final split = text.indexOf('2324');
  if (split < 0) return null;
  final rest = text.substring(split + 4);
  if (rest.length <= 26) return null;
  List<int>? hex(String value) {
    if (value.length.isOdd) return null;
    final out = <int>[];
    for (var i = 0; i < value.length; i += 2) {
      final byte = int.tryParse(value.substring(i, i + 2), radix: 16);
      if (byte == null) return null;
      out.add(byte);
    }
    return out;
  }

  List<int> pad(List<int> value) => value.length >= 16
      ? value.sublist(0, 16)
      : [...value, ...List.filled(16 - value.length, 0x30)];

  final data = hex(rest.substring(0, rest.length - 26));
  final iv = hex(text.substring(text.length - 26));
  final keyHex = text
      .substring(0, split)
      .substring(text.substring(0, split).lastIndexOf('2423') + 4);
  final key = hex(keyHex);
  if (data == null || iv == null || key == null) return null;
  if (data.isEmpty || data.length % 16 != 0) return null;
  final plain = _aes128CbcDecrypt(data, pad(key), pad(iv));
  if (plain == null) return null;
  try {
    return utf8.decode(plain);
  } catch (_) {
    return null;
  }
}

// 纯 Dart AES-128-CBC 解密（无第三方依赖，S 盒由 GF(2^8) 求逆生成）。
List<int>? _aes128CbcDecrypt(List<int> data, List<int> key, List<int> iv) {
  int gfMul(int a, int b) {
    var result = 0;
    while (b != 0) {
      if (b & 1 != 0) result ^= a;
      a = (a << 1) ^ (a & 0x80 != 0 ? 0x11b : 0);
      b >>= 1;
    }
    return result & 0xff;
  }

  int gfInv(int a) {
    if (a == 0) return 0;
    var result = 1;
    for (var i = 0; i < 254; i++) {
      result = gfMul(result, a);
    }
    return result;
  }

  int rotl8(int v, int n) => ((v << n) | (v >> (8 - n))) & 0xff;
  final sbox = List<int>.generate(256, (i) {
    final inv = gfInv(i);
    return (inv ^
            rotl8(inv, 1) ^
            rotl8(inv, 2) ^
            rotl8(inv, 3) ^
            rotl8(inv, 4) ^
            0x63) &
        0xff;
  });
  final invSbox = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    invSbox[sbox[i]] = i;
  }
  // 密钥扩展 44 字。
  final words = List<List<int>>.generate(
    4,
    (i) => key.sublist(i * 4, i * 4 + 4),
  );
  var rcon = 1;
  for (var i = 4; i < 44; i++) {
    var temp = List<int>.from(words[i - 1]);
    if (i % 4 == 0) {
      temp = [
        sbox[temp[1]] ^ rcon,
        sbox[temp[2]],
        sbox[temp[3]],
        sbox[temp[0]],
      ];
      rcon = gfMul(rcon, 2);
    }
    words.add([for (var j = 0; j < 4; j++) words[i - 4][j] ^ temp[j]]);
  }
  List<int> roundKey(int round) => [
    for (var c = 0; c < 4; c++) ...words[round * 4 + c],
  ];
  List<int> decryptBlock(List<int> block) {
    // state 按列主序：state[r + 4c]。
    var state = List<int>.from(block);
    void addRoundKey(int round) {
      final rk = roundKey(round);
      for (var i = 0; i < 16; i++) {
        state[i] ^= rk[i];
      }
    }

    void invShiftRows() {
      final old = List<int>.from(state);
      for (var r = 0; r < 4; r++) {
        for (var c = 0; c < 4; c++) {
          state[r + 4 * c] = old[r + 4 * ((c - r) % 4)];
        }
      }
    }

    void invSubBytes() {
      for (var i = 0; i < 16; i++) {
        state[i] = invSbox[state[i]];
      }
    }

    void invMixColumns() {
      for (var c = 0; c < 4; c++) {
        final a = state.sublist(c * 4, c * 4 + 4);
        state[c * 4] =
            gfMul(a[0], 14) ^
            gfMul(a[1], 11) ^
            gfMul(a[2], 13) ^
            gfMul(a[3], 9);
        state[c * 4 + 1] =
            gfMul(a[0], 9) ^
            gfMul(a[1], 14) ^
            gfMul(a[2], 11) ^
            gfMul(a[3], 13);
        state[c * 4 + 2] =
            gfMul(a[0], 13) ^
            gfMul(a[1], 9) ^
            gfMul(a[2], 14) ^
            gfMul(a[3], 11);
        state[c * 4 + 3] =
            gfMul(a[0], 11) ^
            gfMul(a[1], 13) ^
            gfMul(a[2], 9) ^
            gfMul(a[3], 14);
      }
    }

    addRoundKey(10);
    for (var round = 9; round >= 1; round--) {
      invShiftRows();
      invSubBytes();
      addRoundKey(round);
      invMixColumns();
    }
    invShiftRows();
    invSubBytes();
    addRoundKey(0);
    return state;
  }

  final plain = <int>[];
  var previous = iv;
  for (var offset = 0; offset < data.length; offset += 16) {
    final block = data.sublist(offset, offset + 16);
    final decrypted = decryptBlock(block);
    plain.addAll([for (var i = 0; i < 16; i++) decrypted[i] ^ previous[i]]);
    previous = block;
  }
  if (plain.isEmpty) return null;
  final padding = plain.last;
  if (padding == 0 || padding > 16 || padding > plain.length) return null;
  for (var i = plain.length - padding; i < plain.length; i++) {
    if (plain[i] != padding) return null;
  }
  return plain.sublist(0, plain.length - padding);
}

/// 站点种类：'python'（.py）/ 'java'（csp_*，已不支持，仅用于
/// 明确报错）/ ''（非 Python 爬虫）。与 Go 核心 catvodSiteKind 对齐。
String androidSpiderKindOf(Map<String, dynamic> raw) {
  final api = '${raw['api'] ?? ''}'.trim();
  if (api.startsWith('csp_')) return 'java';
  final path = api.split('?').first.toLowerCase();
  if (path.endsWith('.py') ||
      ((path.contains('/py/') || path.startsWith('py/')) &&
          (path.endsWith('.txt') || path.endsWith('py'))))
    return 'python';
  return '';
}

/// 是否 Python/Java 爬虫站点（导入分流用，与平台无关；
/// java 分流进来只为明确报错，不安装）。
bool isAndroidSpiderSite(Map<String, dynamic> raw) =>
    androidSpiderKindOf(raw).isNotEmpty;

/// 站点 id：与 Go catvodModuleID 同规则（catvod-<key 归一>，≤32），
/// 保证同一站点 JS/Python 形态切换时 id 不变、记录可延续。
/// 非 ASCII key（摸鱼等配置大量中文 key）归一后全是 '-'，旧规则
/// 全部撞成 catvod-site：批量并发 prepare 共用同一 token 互相覆盖，
/// install 消费后其余报「安装已过期」，且装上的也只剩最后一个。
/// 故归一有损（非 ASCII / 超长截断 / 归一为空）时追加原 key 的
/// FNV-1a 哈希后缀区分；纯 ASCII 且不超长的 key 保持旧 id 不变。
String androidSpiderSiteId(String siteKey) {
  if (siteKey.isEmpty) return 'catvod-site';
  final buffer = StringBuffer('catvod-');
  var lossy = false;
  for (final rune in siteKey.toLowerCase().runes) {
    final keep =
        (rune >= 0x61 && rune <= 0x7a) ||
        (rune >= 0x30 && rune <= 0x39) ||
        rune == 0x5f ||
        rune == 0x2d;
    if (rune > 0x7f) lossy = true;
    buffer.write(keep ? String.fromCharCode(rune) : '-');
  }
  var id = buffer.toString().replaceAll(RegExp(r'^-+|-+$'), '');
  if (id.length > 32) lossy = true;
  if (!lossy && id != 'catvod') return id;
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(siteKey)) {
    hash ^= byte;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  var base = id == 'catvod' ? 'catvod-site' : id;
  if (base.length > 23) {
    base = base.substring(0, 23).replaceAll(RegExp(r'-+$'), '');
  }
  return '$base-${hash.toRadixString(16).padLeft(8, '0')}';
}

/// ext 透传形态：字符串原样、对象/数组序列化、缺失为空串。
/// FongMi init(extend) 永远收到字符串，与 Go shim 对齐。
String spiderExtText(Object? ext) {
  if (ext == null) return '';
  if (ext is String) return ext;
  return jsonEncode(ext);
}

/// ext 是否明确的相对路径（./ ../ / 开头，或无特殊字符的
/// .json/.txt/.xml/.php 文件路径）。ext 多数是加密串/token/域名/
/// JSON 文本，必须原样透传给爬虫 init；只有相对路径才按配置
/// 地址补全，与 Go resolveCatvodExt 对齐。
bool isRelativeSpiderExtPath(String ext) {
  final text = ext.trim();
  if (text.isEmpty || text.contains('://')) return false;
  if (text.startsWith('./') || text.startsWith('../') || text.startsWith('/')) {
    return true;
  }
  if (RegExp(r'''[\s+=&;:@#" '<>\\{}\[\](),|^`]''').hasMatch(text)) {
    return false;
  }
  final path = text.split('?').first.toLowerCase();
  for (final suffix in const ['.json', '.txt', '.xml', '.php']) {
    if (path.endsWith(suffix) && path.length > suffix.length) return true;
  }
  return false;
}

/// 本地文件地址（file:// 或本机路径）转文件系统路径；非本地返回 null。
/// 本地影视配置的相对 api/ext 以配置文件所在目录为基准解析后，
/// Python 脚本地址是 file://，下载环节直接读本机文件。
String? androidSpiderLocalPath(String address) {
  final text = address.trim();
  if (text.startsWith('file://')) {
    final uri = Uri.tryParse(text);
    if (uri == null || uri.path.isEmpty) return null;
    try {
      return uri.toFilePath();
    } catch (_) {
      return null;
    }
  }
  if (text.startsWith('/') ||
      text.startsWith('./') ||
      text.startsWith('../') ||
      RegExp(r'^[A-Za-z]:[\\/]').hasMatch(text)) {
    return text;
  }
  return null;
}

/// ext 对象/数组里明确的相对路径字符串（./ ../ / 开头）按配置
/// 基准解析，与 Go resolveCatvodExt 对齐；其余字符串不动。
Object? resolveSpiderExtRelative(Object? ext, Uri base) {
  if (ext is String) {
    final text = ext.trim();
    if (text.startsWith('./') ||
        text.startsWith('../') ||
        (text.startsWith('/') && !text.startsWith('//'))) {
      final resolved = base.resolve(text);
      // 本地基准给爬虫文件系统绝对路径，可直接 open。
      return resolved.scheme == 'file'
          ? resolved.toFilePath()
          : resolved.toString();
    }
    return ext;
  }
  if (ext is Map) {
    return {
      for (final entry in ext.entries)
        entry.key: resolveSpiderExtRelative(entry.value, base),
    };
  }
  if (ext is List) {
    return [for (final item in ext) resolveSpiderExtRelative(item, base)];
  }
  return ext;
}

/// 分类 id 里的筛选编码解码：基础分类~f~base64url(JSON)。
/// 与 explore_feed 编码、catvod_shim catalogPage 解码对齐。
({String tid, Map<String, String> extend}) decodeSpiderCategory(
  String category,
) {
  final at = category.indexOf('~f~');
  if (at < 0) return (tid: category, extend: const {});
  var encoded = category.substring(at + 3);
  encoded = encoded.padRight(
    encoded.length + (4 - encoded.length % 4) % 4,
    '=',
  );
  try {
    final decoded = jsonDecode(utf8.decode(base64Url.decode(encoded)));
    if (decoded is Map) {
      return (
        tid: category.substring(0, at),
        extend: {
          for (final entry in decoded.entries)
            '${entry.key}': '${entry.value ?? ''}',
        },
      );
    }
  } catch (_) {}
  return (tid: category.substring(0, at), extend: const {});
}

String _text(Object? value) => value == null ? '' : '$value';

String _stripHtml(String text) =>
    text.replaceAll(RegExp(r'<[^>]*>'), '').trim();

/// vod → Drama，仿 catvod_shim.js __cvDrama：
/// id 为 `<source>:<vod_id>`，字段逐项对应。
Drama spiderDrama(String source, Map<String, dynamic> vod) {
  // 字段别名容忍：部分脚本用 id/name/pic/title/cover 形态。
  final sourceId = _text(vod['vod_id'] ?? vod['id']);
  return Drama(
    id: '$source:$sourceId',
    source: source,
    sourceId: sourceId,
    title: _stripHtml(_text(vod['vod_name'] ?? vod['name'] ?? vod['title'])),
    cover: _text(vod['vod_pic'] ?? vod['pic'] ?? vod['cover']),
    badge: _text(vod['vod_remarks']),
    category: _text(vod['vod_class']).isNotEmpty
        ? _text(vod['vod_class'])
        : _text(vod['type_name']),
    description: _stripHtml(_text(vod['vod_content'])),
    score: _text(vod['vod_score']),
    onlineDate: _text(vod['vod_year']),
    episodes: intValue(vod['vod_total']),
  );
}

/// 爬虫分页结果 → CatalogPage，仿 catvod_shim.js __cvPageResult：
/// 过滤无 id/无标题项；pagecount>0 按页码判 hasMore，
/// 否则按本页条数是否达到 limit（缺省 20）。
CatalogPage spiderPageResult(
  String source,
  Map<String, dynamic> result,
  int pg,
) {
  final list = result['list'] is List ? result['list'] as List : const [];
  final items = [
    for (final row in list)
      if (row is Map) spiderDrama(source, Map<String, dynamic>.from(row)),
  ].where((item) => item.sourceId.isNotEmpty && item.title.isNotEmpty).toList();
  final current = intValue(result['page']) > 0 ? intValue(result['page']) : pg;
  final pageCount = intValue(result['pagecount']);
  final limit = intValue(result['limit']) > 0 ? intValue(result['limit']) : 20;
  return CatalogPage(
    items,
    hasMore: pageCount > 0 ? current < pageCount : list.length >= limit,
    page: current,
    fresh: true,
  );
}

/// homeContent 结果 → 分类列表（含筛选组），仿 shim categories：
/// class[] 的 type_id/type_name + filters[type_id] 的 key/name/value[{n,v}]。
List<CatalogCategory> spiderCategories(Map<String, dynamic> result) {
  final classes = result['class'] is List ? result['class'] as List : const [];
  final allFilters = result['filters'] is Map
      ? Map<String, dynamic>.from(result['filters'] as Map)
      : const <String, dynamic>{};
  final categories = <CatalogCategory>[];
  for (final row in classes) {
    if (row is! Map) continue;
    final item = Map<String, dynamic>.from(row);
    final id = _text(item['type_id'] ?? item['id'] ?? item['tid']);
    final name = _text(item['type_name'] ?? item['name']);
    if (id.isEmpty || name.isEmpty) continue;
    final groups = allFilters[id] is List ? allFilters[id] as List : const [];
    final filters = <CategoryFilter>[];
    for (final groupRow in groups) {
      if (groupRow is! Map) continue;
      final group = Map<String, dynamic>.from(groupRow);
      final values = <CategoryFilterValue>[];
      // value 形态异常（Map/字符串）时跳过该筛选组，不整站抛错。
      final rawValues = group['value'];
      for (final valueRow in rawValues is List ? rawValues : const []) {
        if (valueRow is! Map) continue;
        final value = Map<String, dynamic>.from(valueRow);
        final valueName = _text(value['n']);
        if (valueName.isEmpty) continue;
        values.add(CategoryFilterValue(valueName, _text(value['v'])));
      }
      final key = _text(group['key']);
      if (key.isEmpty || values.isEmpty) continue;
      filters.add(CategoryFilter(key, _text(group['name']), values));
    }
    categories.add(CatalogCategory(id, name, filters: filters));
  }
  return categories;
}

/// detailContent 结果 → DramaDetail（多线路 PlayLine），仿 shim detail：
/// vod_play_from/vod_play_url 按 $$$ 分线路、# 分集、$ 分标题与播放 id，
/// 播放 id 以 JSON {flag,id} 存进 Episode.raw['videoUrl']，resolve 时取出。
DramaDetail spiderDetail(
  String source,
  String sourceId,
  Map<String, dynamic> result,
) {
  final list = result['list'] is List ? result['list'] as List : const [];
  if (list.isEmpty || list.first is! Map) {
    final message = _text(result['msg']);
    throw AndroidSpiderFailure(message.isEmpty ? tr('站源未返回详情') : message);
  }
  final vod = Map<String, dynamic>.from(list.first as Map);
  var drama = spiderDrama(source, vod);
  if (drama.sourceId.isEmpty) {
    drama = Drama(
      id: '$source:$sourceId',
      source: source,
      sourceId: sourceId,
      title: drama.title,
      cover: drama.cover,
      badge: drama.badge,
      category: drama.category,
      description: drama.description,
      score: drama.score,
      onlineDate: drama.onlineDate,
      episodes: drama.episodes,
    );
  }
  String linesText(Object? value) => value is List
      ? value.map(_text).join(r'$$$')
      : _text(value);
  final flags = linesText(vod['vod_play_from']).split(r'$$$');
  final rawLines = linesText(vod['vod_play_url']).split(r'$$$');
  final lines = <PlayLine>[];
  for (var i = 0; i < rawLines.length; i++) {
    if (rawLines[i].trim().isEmpty) continue;
    final flag = i < flags.length ? flags[i].trim() : '';
    final parts = rawLines[i]
        .split('#')
        .where((part) => part.trim().isNotEmpty)
        .toList();
    final episodes = <Episode>[];
    for (var index = 0; index < parts.length; index++) {
      final part = parts[index];
      final at = part.indexOf(r'$');
      final title = at < 0
          ? tr('第{0}集', [index + 1])
          : part.substring(0, at).trim();
      final playId = at < 0 ? part.trim() : part.substring(at + 1).trim();
      episodes.add(
        Episode({
          'id': '$source:${drama.sourceId}:$flag|$playId',
          'title': title.isEmpty ? tr('第{0}集', [index + 1]) : title,
          'videoUrl': jsonEncode({'flag': flag, 'id': playId}),
          'currentEpisode': index + 1,
        }, index + 1),
      );
    }
    if (episodes.isEmpty) continue;
    lines.add(
      PlayLine(
        id: flag.isEmpty ? 'line-${lines.length + 1}' : flag,
        name: flag.isEmpty ? tr('线路{0}', [lines.length + 1]) : flag,
        episodes: episodes,
      ),
    );
  }
  final episodes = lines.isEmpty ? const <Episode>[] : lines.first.episodes;
  drama = Drama(
    id: drama.id,
    source: drama.source,
    sourceId: drama.sourceId,
    title: drama.title,
    cover: drama.cover,
    badge: drama.badge,
    category: drama.category,
    description: drama.description,
    score: drama.score,
    onlineDate: drama.onlineDate,
    episodes: episodes.length,
  );
  return DramaDetail(
    drama,
    episodes,
    playLines: lines.length > 1 ? lines : const [],
    lineId: lines.isEmpty ? '' : lines.first.id,
  );
}

/// 是否指向不存在的旧本地代理（无端口回环 /proxy）。
/// Python/JS 爬虫经 getProxyUrl/proxyUrl 起随机端口真代理，
/// 带端口的回环 /proxy 视为活服务，放行播放/封面；
/// 只有无端口（默认 80，无服务）才是死地址，明确报错降级。
bool isRemovedLocalProxyAddress(String address) {
  final uri = Uri.tryParse(address.trim());
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  return (host == '127.0.0.1' || host == 'localhost') &&
      (uri.path == '/proxy' || uri.path.startsWith('/proxy/')) &&
      !uri.hasPort;
}

/// playerContent 的 drm clearkey -> 16 字节内容密钥 hex
/// （PlaybackPlan.decryptionKey，mpv decryption_key 用）。
/// 形态容忍与 Go shim 同口径：{type:"clearkey",key:JWK 文本/对象}、
/// {key:"<hex>"}、{key:"<base64url>"}；取不出返回空串不阻断。
String spiderClearkeyHex(Object? drm) {
  try {
    Object? raw = drm;
    if (raw is String) {
      final text = raw.trim();
      if (text.isEmpty) return '';
      try {
        raw = jsonDecode(text);
      } catch (_) {
        raw = {'key': text};
      }
    }
    if (raw is! Map) return '';
    Object? key = raw['key'];
    if (key is String && key.trim().startsWith('{')) {
      try {
        key = jsonDecode(key);
      } catch (_) {}
    }
    var encoded = '';
    if (key is Map && key['keys'] is List && (key['keys'] as List).isNotEmpty) {
      final first = (key['keys'] as List).first;
      if (first is Map) encoded = _text(first['k']).trim();
    } else if (key is String) {
      encoded = key.trim();
    }
    if (encoded.isEmpty) return '';
    if (RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(encoded)) {
      return encoded.toLowerCase();
    }
    final normalized = base64Url.normalize(encoded);
    final bytes = base64Url.decode(normalized);
    if (bytes.length != 16) return '';
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  } catch (_) {
    return '';
  }
}

/// playerContent 结果拆解：播放地址 + header + 是否需网页嗅探 + sample CENC 密钥。
/// parse=1 且非直链时 address 是播放网页，需嗅探出直链（见 web_sniff）；
/// url 可能是 {values,position} 形态；header 透传
/// （Referer/Cookie/User-Agent/Origin 及其余键）。
({String address, Map<String, String> headers, bool needsSniff, String decryptionKey, String cencKey})
spiderPlaybackTarget(Map<String, dynamic> result) {
  var url = result['url'] ?? result['playUrl'] ?? result['data'];
  // 数组形态：[地址] 或 [名称, 地址, 名称, 地址...]（FongMi 多线路
  // 写法），取第一个像地址的元素；元素也可能是 {v}/{url} 对象。
  if (url is List) {
    Object? chosen;
    for (final item in url) {
      final text = item is Map ? _text(item['v'] ?? item['url']) : _text(item);
      if (text.startsWith('http://') ||
          text.startsWith('https://') ||
          text.startsWith('magnet:') ||
          text.contains('.m3u8') ||
          text.contains('.mp4')) {
        chosen = item;
        break;
      }
    }
    url = chosen ?? (url.isEmpty ? '' : url.last);
    if (url is Map) url = url['v'] ?? url['url'] ?? '';
  }
  if (url is Map) {
    final values = url['values'] is List ? url['values'] as List : const [];
    final position = intValue(url['position']);
    final chosen = values.isEmpty
        ? null
        : values[position >= 0 && position < values.length ? position : 0];
    url = chosen is Map ? (chosen['v'] ?? chosen['url'] ?? '') : '';
  }
  final address = _text(url);
  if (address.isEmpty) {
    final message = _text(result['msg']);
    throw AndroidSpiderFailure(message.isEmpty ? tr('站源未返回播放地址') : message);
  }
  if (isRemovedLocalProxyAddress(address)) {
    // 脚本硬编码旧本地代理地址（不经 getProxyUrl 降级）：
    // 明确报错，不拿指向不存在服务的地址去播。
    throw AndroidSpiderFailure(tr('该站点播放地址依赖旧本地代理，暂不支持'));
  }
  final headers = <String, String>{};
  // header/headers 对象与 "Key: Value" 多行文本都全量透传
  // （Authorization/自定义 token 不丢，与 Go 核心同一口径）。
  for (final raw in [result['header'], result['headers']]) {
    if (raw is Map) {
      for (final entry in raw.entries) {
        final value = _text(entry.value);
        if (value.isNotEmpty) headers['${entry.key}'] = value;
      }
    } else if (raw is String) {
      for (final line in raw.split(RegExp(r'\r?\n'))) {
        final at = line.indexOf(':');
        if (at > 0) {
          final value = line.substring(at + 1).trim();
          if (value.isNotEmpty) headers[line.substring(0, at).trim()] = value;
        }
      }
    }
  }
  final decryptionKey = spiderClearkeyHex(result['drm']);
  final cencKey = _extractCencKey(result);
  return (
    address: address,
    headers: headers,
    decryptionKey: decryptionKey,
    cencKey: cencKey,
    // .ts 直链不嗅探（嗅探命中判定排除分片，但站源明确给的 ts 是直链）。
    // 带 drm clearkey 的是加密直链，嗅探会丢密钥/播放头，绝不嗅探。
    needsSniff:
        cencKey.isEmpty &&
        decryptionKey.isEmpty &&
        intValue(result['parse']) == 1 &&
        !isSniffMediaUrl(address) &&
        !RegExp(r'\.ts(\?|$)', caseSensitive: false).hasMatch(address),
  );
}

/// sample 级 CENC 密钥（交壳原生 Go 代理分段解密，mpv 的整文件 decryption_key
/// 解不了）：优先 result['cencKey']/['contentKey']，兼容 drm.type=="cenc"
/// 时的 drm.key；与整文件 clearkey（drm）区分开。取不出返回空串。
String _extractCencKey(Map<String, dynamic> result) {
  for (final field in const ['cencKey', 'contentKey', 'cenc_key']) {
    final value = _text(result[field]);
    if (value.isNotEmpty) return value;
  }
  final drm = result['drm'];
  if (drm is Map) {
    final type = _text(drm['type']).toLowerCase();
    if (type == 'cenc' || type == 'widevine' || type == 'playready') {
      final key = drm['key'];
      if (key is Map && key['keys'] is List && (key['keys'] as List).isNotEmpty) {
        final first = (key['keys'] as List).first;
        if (first is Map) return _text(first['k']);
      } else if (key is String) {
        return key.trim();
      }
    }
  }
  return '';
}

/// playerContent 结果 → PlaybackPlan（直链形态；需嗅探时报错，
/// 嗅探在 AndroidSpiderService.resolve 里异步完成）。
PlaybackPlan spiderPlayback(Map<String, dynamic> result) {
  final target = spiderPlaybackTarget(result);
  if (target.needsSniff) {
    throw AndroidSpiderFailure(tr('网页嗅探未找到播放地址，请重试或换线路'));
  }
  return PlaybackPlan(
    url: target.address,
    headers: target.headers,
    decryptionKey: target.decryptionKey,
  );
}

/// 一个已装（或暂存待确认）的安卓 Python 爬虫站点记录，持久化到
/// support/android-spiders.json，脚本文件在 support/android-spiders/。
class AndroidSpiderSite {
  const AndroidSpiderSite({
    required this.id,
    required this.siteKey,
    required this.name,
    required this.kind,
    required this.api,
    this.ext,
    this.searchable = 1,
    this.quickSearch = 0,
    this.filterable = 1,
    this.playUrl = '',
    this.categories = const [],
    this.scriptPath = '',
    this.configUrl = '',
    this.updatedAt = '',
    this.failure = '',
  });

  /// 站源 id（catvod-<key>），与 Go 模块 id 同规则。
  final String id;
  final String siteKey;
  final String name;

  /// 恒为 'python'（.py）；旧版 java 记录 load 时滤掉。
  final String kind;

  /// .py 地址。
  final String api;
  final Object? ext;
  final int searchable;
  final int quickSearch;
  final int filterable;
  final String playUrl;
  final List<String> categories;

  /// 已下载的 .py 本地绝对路径。
  final String scriptPath;
  final String configUrl;
  final String updatedAt;

  /// 校验失败原因（空=正常，保留字段兼容旧记录）。
  final String failure;

  String get runtime => androidSpiderPythonRuntime;

  SourceSite get site => SourceSite(
    id,
    name,
    [
      tr('FongMi Python 爬虫 · {0}', [api]),
      if (failure.isNotEmpty) tr('校验失败：{0}', [failure]),
    ].join(' · '),
    group: 'catvod-android',
    groupLabel: tr('爬虫站源'),
    pagedSearch: searchable != 0,
    quickSearch: quickSearch != 0,
    recommends: true,
    vipPrompt: false,
  );

  SourceModule module({bool installed = true, String token = ''}) =>
      SourceModule(
        id: id,
        name: name,
        version: '1.0.0',
        description: [
          tr('FongMi Python 爬虫（内置 Python 引擎）。第三方代码可访问网络与本机文件，仅装信任来源。'),
          if (failure.isNotEmpty) tr('校验失败：{0}', [failure]),
        ].join(' '),
        error: failure,
        capabilities: [if (searchable != 0) 'search', 'recommendations'],
        installed: installed,
        previous: installed ? '1.0.0' : '',
        token: token,
        runtime: runtime,
        configUrl: configUrl,
      );

  AndroidSpiderSite copyWith({
    String? name,
    Object? ext,
    int? searchable,
    int? quickSearch,
    int? filterable,
    String? playUrl,
    List<String>? categories,
    String? scriptPath,
    String? configUrl,
    String? api,
    String? updatedAt,
    String? failure,
  }) => AndroidSpiderSite(
    id: id,
    siteKey: siteKey,
    name: name ?? this.name,
    kind: kind,
    api: api ?? this.api,
    ext: ext ?? this.ext,
    searchable: searchable ?? this.searchable,
    quickSearch: quickSearch ?? this.quickSearch,
    filterable: filterable ?? this.filterable,
    playUrl: playUrl ?? this.playUrl,
    categories: categories ?? this.categories,
    scriptPath: scriptPath ?? this.scriptPath,
    configUrl: configUrl ?? this.configUrl,
    updatedAt: updatedAt ?? this.updatedAt,
    failure: failure ?? this.failure,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'siteKey': siteKey,
    'name': name,
    'kind': kind,
    'api': api,
    'ext': ext,
    'searchable': searchable,
    'quickSearch': quickSearch,
    'filterable': filterable,
    'playUrl': playUrl,
    'categories': categories,
    'scriptPath': scriptPath,
    'configUrl': configUrl,
    'updatedAt': updatedAt,
    'failure': failure,
  };

  factory AndroidSpiderSite.fromJson(Map<String, dynamic> json) =>
      AndroidSpiderSite(
        id: _text(json['id']),
        siteKey: _text(json['siteKey']),
        name: _text(json['name']),
        kind: _text(json['kind']),
        api: _text(json['api']),
        ext: json['ext'],
        searchable: intValue(json['searchable']),
        quickSearch: intValue(json['quickSearch']),
        filterable: intValue(json['filterable']),
        playUrl: _text(json['playUrl']),
        categories: (json['categories'] as List? ?? const [])
            .whereType<String>()
            .toList(),
        scriptPath: _text(json['scriptPath']),
        configUrl: _text(json['configUrl']),
        updatedAt: _text(json['updatedAt']),
        failure: _text(json['failure']),
      );
}

class AndroidSpiderService {
  AndroidSpiderService({
    MethodChannel? channel,
    bool? android,
    bool? desktop,
    bool? ios,
    DesktopPythonSpiderHost? desktopHost,
    Future<List<int>> Function(String url, int maxBytes)? downloader,
    Future<String?> Function(String url, Map<String, String> headers)? sniffer,
    this.externalCencOpener,
  }) : _channel = channel ?? const MethodChannel(androidSpiderChannelName),
       _android = android ?? Platform.isAndroid,
       _desktop = desktop ?? isDesktopPlatform,
       _ios = ios ?? Platform.isIOS,
       _desktopHost = desktopHost,
       _downloader = downloader,
       _sniffer = sniffer;

  final MethodChannel _channel;
  final bool _android;
  final bool _desktop;
  final bool _ios;
  DesktopPythonSpiderHost? _desktopHost;
  DesktopPythonSpiderHost get _host =>
      _desktopHost ??= DesktopPythonSpiderHost();
  final Future<List<int>> Function(String url, int maxBytes)? _downloader;
  final Future<String?> Function(String url, Map<String, String> headers)?
  _sniffer;

  /// 外部直链 + sample 级 CENC 密钥 → 壳原生 Go 代理起本地代理。
  /// 由宿主（NativeRepository）注入；为空时回退直连 mpv（桌面/安卓链路）。
  Future<PlaybackPlan> Function({
    required String source,
    required String url,
    required String cencKey,
    Map<String, String> headers,
    String referer,
    String userAgent,
    int quality,
  })? externalCencOpener;

  File? _file;
  Directory? _directory;
  List<AndroidSpiderSite> _sites = const [];

  /// prepare 暂存待确认安装的站点，install(token) 后落盘。
  final _pending = <String, AndroidSpiderSite>{};

  /// token 序号：同一站点被并发 prepare 两次（配置里 key 重复等）
  /// 时 token 也必须唯一，否则后者覆盖前者、前者 install 时
  /// 暂存已被消费，误报「安装已过期」。
  var _pendingSeq = 0;

  /// install 串行锁：并发批量安装时 _sites/_save(.tmp 同名)/_pruneFiles
  /// 不能交错，否则落盘互相覆盖。
  Future<void> _installChain = Future.value();

  /// 爬虫调用在途合并：同一站点 + 方法 + 参数的并发请求复用同一个 Future，
  /// 避免首屏 categories/recommendations/_firstCategoryId 叠加重复打同一
  /// homeContent，放大内嵌 CPython 在主线程的占用次数。仅合并并发，不做结果
  /// 缓存（翻页/换源/刷新仍各自拉取）。
  final Map<String, Future<Map<String, dynamic>>> _inflight = {};

  bool get isAndroid => _android;
  List<AndroidSpiderSite> get installed => List.unmodifiable(_sites);
  List<SourceSite> get sites => [for (final site in _sites) site.site];
  List<SourceModule> get modules => [for (final site in _sites) site.module()];
  bool isAndroidSource(String source) =>
      _sites.any((site) => site.id == source);

  AndroidSpiderSite siteForSource(String source) {
    final site = _sites.where((item) => item.id == source).firstOrNull;
    if (site == null) {
      throw AndroidSpiderFailure(tr('爬虫站源不存在或已被卸载'));
    }
    return site;
  }

  Future<void> load(Directory supportDirectory) async {
    _file = File('${supportDirectory.path}/android-spiders.json');
    _directory = Directory('${supportDirectory.path}/android-spiders');
    // 主记录读坏时回退备份：此前解析失败静默清零，本地 py
    // 站源重启后整批从全部站源消失且无从排查。
    for (final candidate in [_file!, File('${_file!.path}.bak')]) {
      try {
        if (!await candidate.exists()) continue;
        final decoded = jsonDecode(await candidate.readAsString());
        final rows = decoded is Map ? decoded['sites'] : decoded;
        final loaded = [
          for (final row in rows as List? ?? const [])
            if (row is Map)
              AndroidSpiderSite.fromJson(Map<String, dynamic>.from(row)),
        ];
        // 只保留 Python 站点；旧版 Java jar（csp_）记录已不支持，
        // load 时滤掉、落盘并回收其 jar 文件，不留死站。
        _sites = loaded
            .where((site) => site.id.isNotEmpty && site.kind == 'python')
            .toList();
        if (candidate.path.endsWith('.bak')) {
          DiaryService.add('[Spider] 爬虫记录主文件损坏，已从备份恢复 ${_sites.length} 个站点');
          await _save();
        } else if (_sites.length != loaded.length) {
          await _save();
          await _pruneFiles();
        }
        return;
      } catch (failure) {
        DiaryService.add('[Spider] 读取爬虫记录失败（${candidate.path}）：$failure');
      }
    }
    _sites = const [];
  }

  /// 落盘串行锁：安装/后台校验回填/刷新/卸载都会 _save，
  /// 此前并发共用同一 .tmp 互相覆盖，记录可能写坏，
  /// 重启 load 解析失败后本地 py 站源整批消失。
  Future<void> _saveChain = Future.value();

  Future<void> _save() {
    final result = _saveChain.then((_) => _saveNow());
    _saveChain = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _saveNow() async {
    final file = _file;
    if (file == null) {
      throw AndroidSpiderFailure(tr('安卓爬虫配置尚未初始化'));
    }
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      jsonEncode({
        'sites': [for (final site in _sites) site.toJson()],
      }),
      flush: true,
    );
    await temporary.rename(file.path);
    // 备份一份好记录，主文件损坏时 load 回退恢复。
    try {
      await file.copy('${file.path}.bak');
    } catch (_) {}
  }

  /// 导入单个站点（raw 为 Go catvodSites 下发的站点 JSON）：
  /// 下载 .py（上限 4MB），存 support/android-spiders/，经通道
  /// validate 校验后暂存，返回带 token 的 SourceModule 待用户
  /// 确认 install。Java（csp_）直接报错说明跳过。
  Future<SourceModule> prepare(Map<String, dynamic> raw) async {
    final kind = androidSpiderKindOf(raw);
    if (kind == 'java') {
      throw AndroidSpiderFailure(tr('Java 爬虫（csp_）已不支持，已跳过该站点'));
    }
    if (kind.isEmpty) {
      throw AndroidSpiderFailure(tr('不是 Python 爬虫站点'));
    }
    if (kind == 'python' && !_android && !_desktop && !_ios) {
      throw AndroidSpiderFailure(tr('本机不支持 Python 爬虫，已跳过该站点'));
    }
    if (kind == 'python' && _desktop && !_host.available) {
      throw AndroidSpiderFailure(tr('本机缺少内置 Python 运行时，请重装应用后重试'));
    }
    final site = await _download(raw, useCache: true);
    final token = '$androidSpiderTokenPrefix${site.id}:${_pendingSeq++}';
    _pending[token] = site;
    // 载入速度对齐 FongMi：FongMi 导入接口只解析配置、站点点开
    // 才加载脚本；此前 prepare 同步 validate 会逐站 exec 脚本顶层
    // （加载器还要联网下主体），20 个 py 站串行校验拖慢整批载入，
    // 且校验失败本来就不拒装。改后台校验：prepare 下载落盘即返回，
    // 校验结果异步回填 failure 标记（暂存/已装都更新），
    // 点开时真加载成功 _call 会清标记。
    unawaited(_validateInBackground(site, token));
    final existing = _sites.any((item) => item.id == site.id);
    return site.module(installed: existing, token: token);
  }

  Future<void> _validateInBackground(
    AndroidSpiderSite site,
    String token,
  ) async {
    try {
      await _validate(site);
    } on AndroidSpiderFailure catch (failure) {
      final pending = _pending[token];
      if (pending != null && pending.id == site.id) {
        _pending[token] = pending.copyWith(failure: failure.message);
      }
      if (_sites.any((item) => item.id == site.id)) {
        _sites = [
          for (final item in _sites)
            if (item.id == site.id)
              item.copyWith(failure: failure.message)
            else
              item,
        ];
        try {
          await _save();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 确认安装暂存站点：落盘注册（同 id 覆盖），返回站源 id。
  /// 批量并发调用时内部串行落盘，prepare/下载仍可并发。
  Future<String> install(String token) {
    final result = _installChain.then((_) => _installNow(token));
    _installChain = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<String> _installNow(String token) async {
    final site = _pending.remove(token);
    if (site == null) {
      throw AndroidSpiderFailure(tr('安装已过期，请重新导入该站点'));
    }
    _sites = [
      for (final item in _sites)
        // 同 id 覆盖；同 siteKey 的旧 id（如中文 key 旧版撞成的
        // catvod-site）一并清掉，重导入后不残留重复站点。
        if (item.id != site.id &&
            (site.siteKey.isEmpty || item.siteKey != site.siteKey))
          item,
      site,
    ];
    await _save();
    await _pruneFiles();
    return site.id;
  }

  Future<void> uninstall(String id) async {
    _sites = [
      for (final site in _sites)
        if (site.id != id) site,
    ];
    _pending.removeWhere((_, site) => site.id == id);
    await _save();
    await _pruneFiles();
  }

  Future<void> clear() async {
    _sites = const [];
    _pending.clear();
    final file = _file;
    if (file != null && await file.exists()) await file.delete();
    final directory = _directory;
    if (directory != null && await directory.exists()) {
      await directory.delete(recursive: true);
    }
  }

  /// 删除不再被任何已装/暂存站点引用的脚本文件（旧版遗留文件一并回收）。
  Future<void> _pruneFiles() async {
    final directory = _directory;
    if (directory == null || !await directory.exists()) return;
    final referenced = <String>{
      for (final site in [..._sites, ..._pending.values])
        if (site.scriptPath.isNotEmpty) site.scriptPath,
    };
    try {
      await for (final entry in directory.list()) {
        if (entry is File && !referenced.contains(entry.path)) {
          await entry.delete();
        }
      }
    } catch (_) {}
  }

  Future<AndroidSpiderSite> _download(
    Map<String, dynamic> raw, {
    bool useCache = false,
  }) async {
    final directory = _directory;
    if (directory == null) {
      throw AndroidSpiderFailure(tr('安卓爬虫配置尚未初始化'));
    }
    await directory.create(recursive: true);
    final siteKey = _text(raw['key']);
    final id = androidSpiderSiteId(siteKey);
    if (androidSpiderKindOf(raw) == 'java') {
      // 刷新/自愈路径误入同样明确报错，不下载 jar。
      throw AndroidSpiderFailure(tr('Java 爬虫（csp_）已不支持，已跳过该站点'));
    }
    var url = _text(raw['api']).trim();
    // 接口 api 偶有缺点号（./py/乐色图[图]py，实测 py.json）：
    // /py/ 下以 py 结尾但非 .py 时补点号再下载，文件本体带点。
    final urlPath = url.split('?').first.toLowerCase();
    if ((urlPath.contains('/py/') || urlPath.startsWith('py/')) &&
        urlPath.endsWith('py') &&
        !urlPath.endsWith('.py')) {
      final queryIndex = url.indexOf('?');
      url = queryIndex < 0
          ? '${url.substring(0, url.length - 2)}.py'
          : '${url.substring(0, queryIndex - 2)}.py${url.substring(queryIndex)}';
    }
    final uri = Uri.tryParse(url);
    final localPath = androidSpiderLocalPath(url);
    // file:// 只许来自本地文件配置，远程配置塞 file:// 读本机
    // 文件一律拒绝（与 Go classify 对齐）。
    final fromLocalConfig =
        androidSpiderLocalPath(_text(raw['configUrl'])) != null;
    if (localPath == null &&
        (uri == null ||
            (uri.scheme != 'http' && uri.scheme != 'https') ||
            uri.host.isEmpty)) {
      throw AndroidSpiderFailure(
        tr('Python 爬虫地址不是 http(s) 链接（相对路径需从接口地址或本地文件导入）'),
      );
    }
    if (localPath != null && !fromLocalConfig) {
      throw AndroidSpiderFailure(tr('远程接口不能读取本机文件，已拒绝该站点'));
    }
    // 脚本缓存（FongMi 级别）：同站同 api 已装且脚本文件在，
    // 导入/重载接口直接复用本地脚本不重下载（更新走刷新链
    // 强制下载比对）；ext/name 等配置字段仍按新配置生成。
    List<int>? cachedBytes;
    if (useCache && localPath == null) {
      for (final existing in [..._sites, ..._pending.values]) {
        if (existing.id == id &&
            existing.api.trim() == _text(raw['api']).trim() &&
            existing.scriptPath.isNotEmpty) {
          final cached = File(existing.scriptPath);
          if (await cached.exists() && await cached.length() > 0) {
            cachedBytes = await cached.readAsBytes();
          }
          break;
        }
      }
    }
    final bytes =
        cachedBytes ??
        (localPath != null
            ? await _readLocal(localPath, androidSpiderScriptMaxBytes)
            : await _fetch(url, androidSpiderScriptMaxBytes));
    final head = String.fromCharCodes(bytes.take(4096));
    if (head.contains('secspider/') || head.contains('payload.base64:')) {
      throw AndroidSpiderFailure(tr('该模块为加密形态（secspider），需服务端解密，客户端不能直接安装'));
    }
    final digest = sha256.convert(bytes).toString().substring(0, 32);
    final file = File('${directory.path}/$id-$digest.py');
    if (!await file.exists() || await file.length() == 0) {
      await file.writeAsBytes(bytes, flush: true);
    }
    int flag(String key, int fallback) =>
        raw[key] is num ? (raw[key] as num).toInt() : fallback;
    return AndroidSpiderSite(
      id: id,
      siteKey: siteKey,
      name: _text(raw['name']).isEmpty ? siteKey : _text(raw['name']),
      kind: 'python',
      api: _text(raw['api']).trim(),
      ext: _rewriteLocalFileExt(raw['ext'], _text(raw['configUrl'])),
      // FongMi 缺省 searchable/filterable 为 1（与 JS 站点缺省不同）。
      searchable: flag('searchable', 1),
      quickSearch: flag('quickSearch', 0),
      filterable: flag('filterable', 1),
      playUrl: _text(raw['playUrl']),
      categories: (raw['categories'] as List? ?? const [])
          .whereType<String>()
          .toList(),
      scriptPath: file.path,
      configUrl: _text(raw['configUrl']),
      updatedAt: DateTime.now().toUtc().toIso8601String(),
    );
  }

  /// ext 里 FongMi 本地服务文件地址（127.0.0.1:9978/file/<path>）
  /// 重写为本机文件路径：成品包本地导入时按配置文件目录及其上级
  /// 查找（包根/lz/xxx 形态），找到才重写，找不到原样透传由
  /// 爬虫报错。远程配置不重写（本机无此文件）。
  Object? _rewriteLocalFileExt(Object? ext, String configUrl) {
    final configPath = androidSpiderLocalPath(configUrl);
    if (configPath == null) return ext;
    final configDir = File(configPath).parent.path;
    Object? rewrite(Object? value) {
      if (value is String) {
        final match = RegExp(
          r'^https?://(?:127\.0\.0\.1|localhost):9978/file/(.+)$',
        ).firstMatch(value.trim());
        if (match == null) return value;
        final relative = Uri.decodeComponent(match.group(1)!);
        for (final root in [configDir, File(configDir).parent.path]) {
          final candidate = File('$root/$relative');
          if (candidate.existsSync()) return candidate.path;
        }
        return value;
      }
      if (value is Map) {
        return {
          for (final entry in value.entries) entry.key: rewrite(entry.value),
        };
      }
      if (value is List) return [for (final item in value) rewrite(item)];
      return value;
    }

    return rewrite(ext);
  }

  Future<List<int>> _readLocal(String path, int maxBytes) async {
    final file = File(path);
    try {
      final length = await file.length();
      if (length > maxBytes) {
        throw AndroidSpiderFailure(tr('下载文件超过大小上限，已拒绝安装'));
      }
      return await file.readAsBytes();
    } on AndroidSpiderFailure {
      rethrow;
    } catch (_) {
      throw AndroidSpiderFailure(tr('读取本地文件失败：{0}', [path]));
    }
  }

  Future<List<int>> _fetch(String url, int maxBytes) async {
    final downloader = _downloader;
    if (downloader != null) {
      final bytes = await downloader(url, maxBytes);
      if (bytes.length > maxBytes) {
        throw AndroidSpiderFailure(tr('下载文件超过大小上限，已拒绝安装'));
      }
      return bytes;
    }
    // 多 UA 轮换：接口站常按影视类 UA 下发配置/脚本，
    // 某个 UA 被拒（非 2xx/连接失败）就换下一个，全失败才报错。
    AndroidSpiderFailure? lastFailure;
    // 总时限 90 秒：UA 轮换不能每换一个就重新等满，
    // 否则死站单站能拖数分钟，批量导入看起来像一直安装中。
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    for (final userAgent in androidSpiderUserAgents) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= const Duration(seconds: 5)) break;
      final attempt = remaining < const Duration(seconds: 30)
          ? remaining
          : const Duration(seconds: 30);
      final client = HttpClient()..connectionTimeout = attempt;
      try {
        final request = await client
            .getUrl(Uri.parse(normalizeAndroidSpiderUrl(url)))
            .timeout(attempt);
        request.headers.set(HttpHeaders.userAgentHeader, userAgent);
        final response = await request.close().timeout(attempt);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          await response.drain<void>().catchError((_) {});
          lastFailure = AndroidSpiderFailure(
            tr('下载失败（HTTP {0}）', [response.statusCode]),
          );
          continue;
        }
        final builder = BytesBuilder(copy: false);
        await for (final chunk in response.timeout(attempt)) {
          builder.add(chunk);
          if (builder.length > maxBytes) {
            throw AndroidSpiderFailure(tr('下载文件超过大小上限，已拒绝安装'));
          }
        }
        // 服务端提前断开（实测接口站脚本下载常 IncompleteRead）：
        // 声明长度与实际不符按失败换 UA 重试，不把截断脚本装上。
        final declared = response.contentLength;
        if (declared > 0 && builder.length != declared) {
          lastFailure = AndroidSpiderFailure(tr('下载不完整，请检查网络后重试'));
          continue;
        }
        return builder.takeBytes();
      } on AndroidSpiderFailure {
        rethrow;
      } on TimeoutException {
        lastFailure = AndroidSpiderFailure(tr('下载超时，请检查网络后重试'));
      } on SocketException {
        lastFailure = AndroidSpiderFailure(tr('无法连接下载地址，请检查网络'));
      } on HttpException {
        // 连接被对端关闭/响应截断：换下一个 UA 重试。
        lastFailure = AndroidSpiderFailure(tr('下载不完整，请检查网络后重试'));
      } finally {
        client.close(force: true);
      }
    }
    throw lastFailure ?? AndroidSpiderFailure(tr('下载失败，请检查网络后重试'));
  }

  Map<String, Object?> _channelArgs(
    AndroidSpiderSite site, {
    String method = '',
    List<Object?> args = const [],
  }) => {
    'kind': site.kind,
    'siteId': site.id,
    // 配置里的站点 key：Python 侧注入 siteKey（缓存隔离）。
    'siteKey': site.siteKey,
    'scriptPath': site.scriptPath,
    'ext': spiderExtText(site.ext),
    'method': method,
    'args': args,
  };

  Future<void> _validate(AndroidSpiderSite site) async {
    if (site.kind == 'python' && !_android) {
      if (_desktop) {
        try {
          await _host.validate(site.scriptPath);
        } on PythonSpiderHostFailure catch (failure) {
          throw AndroidSpiderFailure(failure.message);
        }
        return;
      }
      // iOS 走同名 MethodChannel（内嵌 CPython 宿主）；无内嵌运行时的
      // 其它环境在桥侧 MissingPlugin/PlatformException 收敛后报错。
      if (!_ios) {
        throw AndroidSpiderFailure(tr('本机不支持 Python 爬虫，已跳过该站点'));
      }
    }
    try {
      // 原生侧单次 60 秒超时；Dart 侧再兜一层，通道无响应时
      // 该站按失败跳过，不拖住整批安装。
      await _channel
          .invokeMethod<Object?>('validate', _channelArgs(site))
          .timeout(const Duration(seconds: 75));
    } on TimeoutException {
      throw AndroidSpiderFailure(tr('爬虫校验超时，已跳过该站点'));
    } on PlatformException catch (failure) {
      throw AndroidSpiderFailure(
        failure.message?.isNotEmpty == true
            ? failure.message!
            : tr('爬虫校验失败，该站点无法加载'),
      );
    } on MissingPluginException {
      throw AndroidSpiderFailure(tr('当前版本缺少安卓爬虫通道，无法安装该站点'));
    }
  }

  /// 脚本文件缺失自愈：文件被清缓存、刷新竞态删掉或记录路径
  /// 失效时，按站点记录的 api 地址自动重下载并更新记录，
  /// 不让用户看到「Python 脚本不存在」后手动重导入。force 时不查
  /// 现有文件直接重下（调用已报文件不存在时）。
  Future<AndroidSpiderSite> _healSiteFile(
    AndroidSpiderSite site, {
    bool force = false,
  }) async {
    final path = site.scriptPath;
    if (!force && path.isNotEmpty) {
      final file = File(path);
      if (await file.exists() && await file.length() > 0) return site;
    }
    final refreshed = await _download(_rawOf(site));
    if (_sites.any((item) => item.id == site.id)) {
      _sites = [
        for (final item in _sites)
          if (item.id == site.id) refreshed else item,
      ];
      await _save();
      await _pruneFiles();
    }
    return refreshed;
  }

  bool _isMissingFileFailure(AndroidSpiderFailure failure) {
    final message = failure.message;
    return message.contains('脚本不存在') || message.contains('No such file');
  }

  /// 经通道调用爬虫五入口，返回解析后的 JSON 对象。
  /// 调用前自检脚本文件，缺失自动重下载；调用中报文件不存在
  /// （检查后被删等竞态）强制重下载后重试一次。
  Future<Map<String, dynamic>> _call(
    AndroidSpiderSite site,
    String method,
    List<Object?> args,
  ) async {
    final current = await _healSiteFile(site);
    final dedupKey = '${current.id}|$method|${jsonEncode(args)}';
    final existing = _inflight[dedupKey];
    if (existing != null) return existing;
    final future = _invokeCall(current, method, args).whenComplete(() {
      _inflight.remove(dedupKey);
    });
    _inflight[dedupKey] = future;
    return future;
  }

  Future<Map<String, dynamic>> _invokeCall(
    AndroidSpiderSite site,
    String method,
    List<Object?> args,
  ) async {
    final sw = Stopwatch()..start();
    Map<String, dynamic> result;
    try {
      result = await _callOnce(site, method, args);
      if (site.failure.isNotEmpty &&
          _sites.any((item) => item.id == site.id)) {
        _sites = [
          for (final item in _sites)
            if (item.id == site.id) item.copyWith(failure: '') else item,
        ];
        await _save();
      }
    } on AndroidSpiderFailure catch (failure) {
      if (!_isMissingFileFailure(failure)) {
        _spiderDiag(
            site.id, method, '失败 ${sw.elapsedMilliseconds}ms ${_truncDiag(failure.message, 120)}');
        rethrow;
      }
      final healed = await _healSiteFile(site, force: true);
      result = await _callOnce(healed, method, args);
    }
    sw.stop();
    _spiderDiag(site.id, method, '成功 ${_resultBrief(result)} ${sw.elapsedMilliseconds}ms');
    return result;
  }

  /// 调用结果摘要：列表条数 / 顶层键，供诊断判断爬虫返回是否为空。
  String _resultBrief(Map<String, dynamic> result) {
    if (result.isEmpty) return '空对象';
    final list = result['list'];
    if (list is List) return 'list=${list.length}';
    final values = result['values'];
    if (values is List) return 'values=${values.length}';
    return '键=${result.keys.join(",")}';
  }

  Future<Map<String, dynamic>> _callOnce(
    AndroidSpiderSite site,
    String method,
    List<Object?> args,
  ) async {
    final String? raw;
    if (site.kind == 'python' && !_android) {
      if (_desktop) {
        try {
          raw = await _host.call(
            site.scriptPath,
            ext: spiderExtText(site.ext),
            method: method,
            args: args,
            siteKey: site.siteKey,
          );
        } on PythonSpiderHostFailure catch (failure) {
          throw AndroidSpiderFailure(failure.message);
        }
        return _decodeCallResult(raw);
      }
      if (!_ios) {
        throw AndroidSpiderFailure(tr('本机不支持 Python 爬虫，已跳过该站点'));
      }
    }
    try {
      raw = await _channel.invokeMethod<String>(
        'call',
        _channelArgs(site, method: method, args: args),
      ).timeout(const Duration(seconds: 75));
    } on TimeoutException {
      _spiderDiag(site.id, method, '调用超时(75s)');
      throw AndroidSpiderFailure(tr('爬虫调用超时，请重试或换站点'));
    } on PlatformException catch (failure) {
      final detail = failure.message?.isNotEmpty == true
          ? failure.message!
          : tr('爬虫调用失败，请重试');
      _spiderDiag(site.id, method, '原生异常[${failure.code}] ${_truncDiag(detail, 160)}');
      throw AndroidSpiderFailure(detail);
    } on MissingPluginException {
      _spiderDiag(site.id, method, '缺少爬虫通道插件');
      throw AndroidSpiderFailure(tr('当前版本缺少安卓爬虫通道'));
    }
    return _decodeCallResult(raw);
  }

  Map<String, dynamic> _decodeCallResult(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const {};
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      // action 等入口直接返回纯文本/多行诊断摘要，按文本带回来，
      // 避免被当成无法识别的数据整段丢弃。
      return {'text': raw.trim()};
    }
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    if (decoded is List) return {'list': decoded};
    if (decoded is String) return {'text': decoded};
    return const {};
  }

  /// 诊断日记：爬虫调用 / 封面 / 播放地址落盘，供真机 0B/s、卡顿定位。
  void _spiderDiag(String siteId, String stage, String message) {
    DiaryService.add('[Spider] ${siteId.isEmpty ? "-" : siteId} $stage $message');
  }

  String _truncDiag(String? value, [int n = 60]) {
    final text = _text(value);
    return text.length <= n ? text : '${text.substring(0, n)}…';
  }

  /// 失败时拉一次脚本自带诊断（红果等站 action("diag") 返回最近失败
  /// 摘要）；容错：不支持 / 失败都静默，不影响主流程。
  Future<void> _attachSiteDiag(AndroidSpiderSite site) async {
    try {
      final result = await _call(site, 'action', ['diag']);
      if (result.isNotEmpty) {
        // 优先取脚本回读的原始文本（含最近若干条打点），避免整包 jsonEncode
        // 转义吃掉篇幅；截断放宽到 2400，完整带出最后 12 条建流打点
        // （server listen / http request / session build / sign hit / quality try / route）。
        final raw = result['text'];
        final message = raw is String ? raw : jsonEncode(result);
        _spiderDiag(site.id, 'diag', _truncDiag(message, 2400));
      }
    } catch (_) {
      // 不支持 action/diag 的站点忽略。
    }
  }

  /// 公开入口：播放器停滞/报错时按 source 回读站点脚本自带诊断
  /// （红果等 action("diag") 返回最近失败摘要与最近打点）。容错静默。
  Future<void> attachDiag(String source) async {
    if (!isAndroidSource(source)) {
      // 诊断期留标记：区分旧包（无此入口）、站点未匹配、回读报错。
      _spiderDiag(source, 'diag', '站点未匹配');
      return;
    }
    try {
      await _attachSiteDiag(siteForSource(source));
    } catch (e) {
      _spiderDiag(source, 'diag', '回读异常: ${_truncDiag(e.toString(), 120)}');
    }
  }

  final _firstCategoryCache = <String, String>{};

  Future<String> _firstCategoryId(AndroidSpiderSite site) async {
    final cached = _firstCategoryCache[site.id];
    if (cached != null) return cached;
    try {
      final result = await _call(site, 'homeContent', [true]);
      final categories = spiderCategories(result);
      final first = categories.isEmpty ? '' : categories.first.id;
      if (first.isNotEmpty) _firstCategoryCache[site.id] = first;
      return first;
    } catch (_) {
      return '';
    }
  }

  Future<List<CatalogCategory>> categories(String source) async {
    final site = siteForSource(source);
    final result = await _call(site, 'homeContent', [true]);
    final categories = spiderCategories(result);
    if (categories.isNotEmpty) {
      _firstCategoryCache[site.id] = categories.first.id;
    }
    return [CatalogCategory.all, ...categories];
  }

  /// 目录：query 非空走 searchContent，否则 categoryContent；
  /// category 里的 ~f~ 筛选编码解码为 extend 透传。
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
  }) async {
    final site = siteForSource(source);
    final pg = page < 1 ? 1 : page;
    if (query.trim().isNotEmpty) {
      final result = await _call(site, 'searchContent', [
        query.trim(),
        false,
        '$pg',
      ]);
      return spiderPageResult(source, result, pg);
    }
    final decoded = decodeSpiderCategory(category);
    var tid = decoded.tid;
    if (tid.isEmpty && decoded.extend.isEmpty) {
      // 「全部」分类 tid 为空：多数 .py 脚本对空 tid 直接回空列表
      // （FongMi 无全部、默认首分类）。先解析首分类再查，
      // 解析不到时回退推荐链，避免整站看起来没数据。
      tid = await _firstCategoryId(site);
      if (tid.isEmpty) {
        return recommendations(source, more: pg > 1);
      }
    }
    final result = await _call(site, 'categoryContent', [
      tid,
      '$pg',
      true,
      decoded.extend,
    ]);
    final catalogPage = spiderPageResult(source, result, pg);
    if (catalogPage.items.isEmpty && decoded.tid.isEmpty && pg == 1) {
      // 首分类当下为空（上游限流等）：推荐链再试 homeVideo/其余分类。
      final fallback = await recommendations(source);
      if (fallback.items.isNotEmpty) return fallback;
    }
    return catalogPage;
  }

  /// 推荐：优先 homeVideoContent，无可用列表时回退 homeContent 的
  /// list；贝乐虎这类站 home 只返回分类、list 为空，再回退靠前
  /// 分类（categoryContent）首屏，否则首页 Hero 永远空白转圈。
  /// 任一步抛错不中断回退链；全部失败才把首个错误抛出。
  /// 爬虫推荐无分页概念，more 时返回空页结束加载。
  Future<CatalogPage> recommendations(
    String source, {
    bool more = false,
    bool force = false,
  }) async {
    final site = siteForSource(source);
    if (more) return CatalogPage(const [], fresh: true);
    bool usable(CatalogPage page) =>
        page.items.any((item) => item.cover.isNotEmpty);
    Object? failure;
    CatalogPage? fallback;
    try {
      final result = await _call(site, 'homeVideoContent', const []);
      final page = spiderPageResult(source, result, 1);
      if (usable(page)) {
        return CatalogPage(page.items, hasMore: false, fresh: true);
      }
      if (page.items.isNotEmpty) fallback = page;
    } catch (error) {
      failure = error;
    }
    var categories = const <CatalogCategory>[];
    try {
      final result = await _call(site, 'homeContent', [true]);
      // 先取 list 再解析分类：分类形态异常抛错时不能连带丢掉
      // 已经可用的推荐列表、也不能中断后面的分类回退。
      final page = spiderPageResult(source, result, 1);
      if (usable(page)) {
        return CatalogPage(page.items, hasMore: false, fresh: true);
      }
      if (page.items.isNotEmpty) fallback ??= page;
      categories = spiderCategories(result);
    } catch (error) {
      failure ??= error;
    }
    for (final category in categories.take(3)) {
      try {
        final result = await _call(site, 'categoryContent', [
          category.id,
          '1',
          true,
          const <String, String>{},
        ]);
        final page = spiderPageResult(source, result, 1);
        if (usable(page)) {
          return CatalogPage(page.items, hasMore: false, fresh: true);
        }
        if (page.items.isNotEmpty) fallback ??= page;
      } catch (error) {
        failure ??= error;
      }
    }
    if (fallback != null) {
      return CatalogPage(fallback.items, hasMore: false, fresh: true);
    }
    if (failure != null) throw failure;
    return CatalogPage(const [], hasMore: false, fresh: true);
  }

  Future<List<String>> suggestions(String source, String query) async {
    if (query.trim().isEmpty) return const [];
    final page = await catalog(source, query: query.trim());
    return page.items.map((item) => item.title).take(10).toList();
  }

  Future<DramaDetail> detail(Drama drama) async {
    final site = siteForSource(drama.source);
    final result = await _call(site, 'detailContent', [
      [drama.sourceId],
    ]);
    return spiderDetail(drama.source, drama.sourceId, result);
  }

  Future<PlaybackPlan> resolve(Drama drama, Episode episode) async {
    final site = siteForSource(drama.source);
    var flag = '';
    var playId = _text(episode.raw['videoUrl']);
    try {
      final parsed = jsonDecode(playId);
      if (parsed is Map) {
        flag = _text(parsed['flag']);
        playId = _text(parsed['id']);
      }
    } catch (_) {}
    Map<String, dynamic> result;
    try {
      result = await _call(site, 'playerContent', [
        flag,
        playId,
        const <String>[],
      ]);
    } on AndroidSpiderFailure {
      _spiderDiag(site.id, 'playerContent', '取流失败，拉取脚本诊断');
      await _attachSiteDiag(site);
      rethrow;
    }
    final target = spiderPlaybackTarget(result);
    _spiderDiag(site.id, 'playerContent',
        '地址=${_truncDiag(target.address, 80)} 嗅探=${target.needsSniff} 头=${target.headers.keys.join(",")}');
    // sample 级 CENC 直链：mpv 的整文件 decryption_key 解不了，交壳原生 Go
    // 代理起本地代理分段解密（与内置红果 JS 同口径）。opener 未注入时
    // （桌面/安卓链路）回退直连，不阻断。
    if (target.cencKey.isNotEmpty && externalCencOpener != null) {
      final referer =
          target.headers['Referer'] ?? target.headers['referer'] ?? '';
      final userAgent =
          target.headers['User-Agent'] ?? target.headers['user-agent'] ?? '';
      return await externalCencOpener!(
        source: site.id,
        url: target.address,
        cencKey: target.cencKey,
        headers: target.headers,
        referer: referer,
        userAgent: userAgent,
        quality: 0,
      );
    }
    if (!target.needsSniff) {
      return PlaybackPlan(
        url: target.address,
        headers: target.headers,
        decryptionKey: target.decryptionKey,
      );
    }
    // parse=1 网页嗅探：静态提取 + 安卓 WebView 真加载找直链。
    final sniffed =
        await (_sniffer?.call(target.address, target.headers) ??
            sniffMediaUrl(
              target.address,
              target.headers,
              channel: _channel,
              android: _android,
            ));
    if (sniffed == null || sniffed.isEmpty) {
      _spiderDiag(site.id, 'playerContent', '网页嗅探未找到直链');
      throw AndroidSpiderFailure(tr('网页嗅探未找到播放地址，请重试或换线路'));
    }
    final headers = {...target.headers};
    headers.putIfAbsent('Referer', () => target.address);
    return PlaybackPlan(url: sniffed, headers: headers);
  }

  /// 封面直链下载（限大小）；非 http(s) 封面直接报错。
  Future<List<int>> coverBytes(Drama drama) async {
    siteForSource(drama.source);
    if (isRemovedLocalProxyAddress(drama.cover)) {
      _spiderDiag(drama.source, 'cover', '旧本地代理地址=${_truncDiag(drama.cover, 80)}');
      throw AndroidSpiderFailure(tr('海报暂不可用'));
    }
    final uri = Uri.tryParse(drama.cover);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      _spiderDiag(drama.source, 'cover', '封面地址非法 raw=${_truncDiag(drama.cover, 80)}');
      throw AndroidSpiderFailure(tr('海报暂不可用'));
    }
    try {
      return await _fetch(drama.cover, androidSpiderCoverMaxBytes);
    } catch (e) {
      _spiderDiag(drama.source, 'cover', '封面下载失败 ${_truncDiag(e.toString(), 120)}');
      rethrow;
    }
  }

  /// 刷新全部已装安卓爬虫：重拉订阅配置更新 ext/api 并
  /// 重下载校验，失败保留旧版。force=false 时 24 小时内更新过的
  /// 跳过（与 Go catvodRefresh 节流对齐）。返回与 Go 相同形态的
  /// 结果行 {id,name,updated,skipped?,error?}。
  Future<List<Map<String, dynamic>>> refresh({bool force = false}) async {
    final results = <Map<String, dynamic>>[];
    for (final site in List.of(_sites)) {
      final result = <String, dynamic>{
        'id': site.id,
        'name': site.name,
        'updated': false,
      };
      try {
        final updated = await _refreshSite(site, force: force);
        if (updated == null) {
          result['skipped'] = true;
        } else {
          result['updated'] = updated;
          result['name'] = siteForSource(site.id).name;
        }
      } catch (failure) {
        result['error'] = '$failure';
      }
      results.add(result);
    }
    return results;
  }

  /// 返回是否实际更新；null 表示节流跳过。
  Future<bool?> _refreshSite(
    AndroidSpiderSite site, {
    required bool force,
  }) async {
    if (!force) {
      final updatedAt = DateTime.tryParse(site.updatedAt);
      if (updatedAt != null &&
          DateTime.now().toUtc().difference(updatedAt) <
              const Duration(hours: 24)) {
        return null;
      }
    }
    if (site.configUrl.isEmpty) {
      // 无订阅地址：只重下载校验现有脚本，确认仍可用。
      final refreshed = await _download(_rawOf(site));
      await _validate(refreshed);
      return _replace(site, refreshed);
    }
    final localConfig = androidSpiderLocalPath(site.configUrl);
    final bytes = localConfig != null
        ? await _readLocal(localConfig, 4 << 20)
        : await _fetch(site.configUrl, 4 << 20);
    final Object? decoded;
    try {
      // 订阅配置可能是 base64/图片伪装格式，统一还原后再解析。
      final text = decodeAndroidSpiderConfig(bytes);
      if (text == null) throw const FormatException('not a config');
      decoded = jsonDecode(text);
    } catch (_) {
      throw AndroidSpiderFailure(tr('订阅配置不是有效的 JSON，保留现有版本'));
    }
    if (decoded is! Map) {
      throw AndroidSpiderFailure(tr('订阅配置不是有效的 JSON，保留现有版本'));
    }
    final config = Map<String, dynamic>.from(decoded);
    final rows = config['sites'] is List ? config['sites'] as List : const [];
    Map<String, dynamic>? matched;
    for (final row in rows) {
      if (row is Map && _text(row['key']) == site.siteKey) {
        matched = Map<String, dynamic>.from(row);
        break;
      }
    }
    if (matched == null) {
      throw AndroidSpiderFailure(tr('订阅配置里已没有该站点，保留现有版本'));
    }
    matched['configUrl'] = site.configUrl;
    final kind = androidSpiderKindOf(matched);
    if (kind != site.kind) {
      throw AndroidSpiderFailure(tr('订阅里该站点类型已变化，保留现有版本'));
    }
    _resolveRelative(matched, site.configUrl);
    final refreshed = await _download(matched);
    await _validate(refreshed);
    return _replace(site, refreshed);
  }

  Map<String, dynamic> _rawOf(AndroidSpiderSite site) => {
    'key': site.siteKey,
    'name': site.name,
    'api': site.api,
    'ext': site.ext,
    'searchable': site.searchable,
    'quickSearch': site.quickSearch,
    'filterable': site.filterable,
    'playUrl': site.playUrl,
    'categories': site.categories,
    'configUrl': site.configUrl,
  };

  /// 订阅配置里的相对地址（api/ext）按配置地址补全，
  /// 与 Go classifyCatvodSite 行为对齐（Dart 刷新不经 Go 分类）。
  void _resolveRelative(Map<String, dynamic> raw, String configUrl) {
    final localPath = androidSpiderLocalPath(configUrl);
    final base = localPath != null
        ? Uri.file(localPath)
        : Uri.tryParse(configUrl);
    if (base == null) return;
    String resolve(String value) {
      if (value.isEmpty || value.contains('://')) return value;
      return base.resolve(value).toString();
    }

    raw['api'] = resolve(_text(raw['api']).trim());
    final ext = raw['ext'];
    if (ext is String && isRelativeSpiderExtPath(ext)) {
      final resolved = base.resolve(ext.trim());
      raw['ext'] = resolved.scheme == 'file'
          ? resolved.toFilePath()
          : resolved.toString();
    } else if (ext is Map || ext is List) {
      raw['ext'] = resolveSpiderExtRelative(ext, base);
    }
  }

  Future<bool> _replace(
    AndroidSpiderSite previous,
    AndroidSpiderSite refreshed,
  ) async {
    final changed =
        refreshed.api != previous.api ||
        spiderExtText(refreshed.ext) != spiderExtText(previous.ext) ||
        refreshed.scriptPath != previous.scriptPath ||
        refreshed.name != previous.name ||
        refreshed.searchable != previous.searchable;
    final stamped = refreshed.copyWith(
      updatedAt: DateTime.now().toUtc().toIso8601String(),
    );
    _sites = [
      for (final item in _sites)
        if (item.id == previous.id) stamped else item,
    ];
    await _save();
    await _pruneFiles();
    return changed;
  }
}
