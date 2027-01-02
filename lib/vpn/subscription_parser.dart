/// VPN 订阅解析（纯 Dart，无 Flutter 依赖，可单测）。
///
/// 支持三种订阅格式：
/// 1. Clash / Mihomo YAML（含 proxies / proxy-groups / proxy-providers）：
///    原文保留，只做必要项注入（见 [injectClashConfig]），
///    同时轻量提取节点名/类型与分组名/成员供 UI 列表展示。
/// 2. Base64 URI 列表：整体 base64（标准或 urlsafe，可带换行）解码后逐行 URI。
/// 3. 明文 URI 列表：逐行 URI。
///
/// URI 逐条转成 Mihomo `proxies` 配置项（结构化 Map），再序列化为 YAML 文本。
/// 单条解析失败只跳过并计数，不整单失败；错误信息只含协议名，不含凭据。
library;

import 'dart:convert';

enum SubscriptionFormat { clashYaml, base64UriList, plainUriList }

class ProxyNodeInfo {
  const ProxyNodeInfo({required this.name, required this.type});
  final String name;
  final String type;
}

class ProxyGroupInfo {
  const ProxyGroupInfo({
    required this.name,
    required this.type,
    required this.members,
    this.now = '',
    this.usesProviders = false,
    this.testUrl = '',
  });
  final String name;
  final String type;

  /// 成员名（节点名或其它分组名，可能含 DIRECT / REJECT）。
  final List<String> members;

  /// 当前选中成员（核心同步后才有，本地解析为空）。
  final String now;

  /// 成员来自 proxy-providers（`use:`），本地解析不到具体节点，
  /// 需核心启动后以 proxy.groups() 为准。
  final bool usesProviders;

  /// 分组自带的测速 URL（核心 proxy.groups 的 testUrl，源自订阅
  /// url-test 分组的 url）。FlClash 按分组 testUrl 测延迟，我方
  /// 对齐：有则用它测，没有才用默认 gstatic。订阅常写
  /// http://www.gstatic.com/generate_204，与 https 口径差一截。
  final String testUrl;
}

class ParsedSubscription {
  const ParsedSubscription({
    required this.format,
    required this.rawContent,
    required this.nodes,
    required this.groups,
    required this.skippedCount,
    required this.skippedReasons,
    this.proxies = const [],
    this.hasProxyProviders = false,
  });

  final SubscriptionFormat format;

  /// 订阅原文（YAML 型为 YAML 全文；URI 型为解码后的 URI 列表文本）。
  final String rawContent;

  final List<ProxyNodeInfo> nodes;
  final List<ProxyGroupInfo> groups;

  /// URI 型订阅解析出的 proxies 配置项；YAML 型为空（原文透传给核心）。
  final List<Map<String, Object?>> proxies;

  final int skippedCount;

  /// 跳过原因（只含协议名与原因类别，不含节点凭据）。
  final List<String> skippedReasons;

  /// YAML 型订阅是否含 proxy-providers（节点由核心拉取，本地列表可能为空）。
  final bool hasProxyProviders;

  bool get isUsable => nodes.isNotEmpty || hasProxyProviders;

  /// 生成可直接交给核心的完整配置文本。
  ///
  /// - YAML 型：原文 + 必要项注入（dns/mixed-port/mode 等覆盖、tun 关闭、
  ///   external-controller/secret 移除），保留订阅自带分组与规则。
  /// - URI 型：由 [buildClashConfig] 生成完整配置（默认分组/规则/dns）。
  ///
  /// 本地代理模式（非系统 VPN）：核心只监听 127.0.0.1 mixed-port，
  /// tun 强制关闭；原生侧可改 mixed-port 并通过 start 返回实际端口。
  String buildConfig({String mode = 'rule'}) => switch (format) {
    SubscriptionFormat.clashYaml => injectClashConfig(rawContent, mode: mode),
    _ => buildClashConfig(proxies, mode: mode),
  };
}

/// subscription-userinfo 响应头解析结果。
class SubscriptionUserInfo {
  const SubscriptionUserInfo({
    this.upload = 0,
    this.download = 0,
    this.total = 0,
    this.expire = 0,
  });
  final int upload;
  final int download;
  final int total;

  /// Unix 秒，0 表示未知/不限。
  final int expire;

  int get used => upload + download;
  DateTime? get expireDate =>
      expire > 0 ? DateTime.fromMillisecondsSinceEpoch(expire * 1000) : null;

  Map<String, Object?> toJson() => {
    'upload': upload,
    'download': download,
    'total': total,
    'expire': expire,
  };

  factory SubscriptionUserInfo.fromJson(Map<String, Object?> json) =>
      SubscriptionUserInfo(
        upload: (json['upload'] as num?)?.toInt() ?? 0,
        download: (json['download'] as num?)?.toInt() ?? 0,
        total: (json['total'] as num?)?.toInt() ?? 0,
        expire: (json['expire'] as num?)?.toInt() ?? 0,
      );
}

SubscriptionUserInfo? parseSubscriptionUserInfo(String? header) {
  if (header == null || header.trim().isEmpty) return null;
  final values = <String, int>{};
  for (final part in header.split(';')) {
    final eq = part.indexOf('=');
    if (eq <= 0) continue;
    final key = part.substring(0, eq).trim().toLowerCase();
    final value = int.tryParse(part.substring(eq + 1).trim());
    if (value != null) values[key] = value;
  }
  if (values.isEmpty) return null;
  return SubscriptionUserInfo(
    upload: values['upload'] ?? 0,
    download: values['download'] ?? 0,
    total: values['total'] ?? 0,
    expire: values['expire'] ?? 0,
  );
}

/// 从响应头提取订阅名称：profile-title（可为 `base64:` 前缀）优先，
/// 其次 content-disposition 的 filename / filename*。
String? subscriptionNameFromHeaders(Map<String, String> headers) {
  String? lookup(String name) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name) return entry.value;
    }
    return null;
  }

  final title = lookup('profile-title')?.trim();
  if (title != null && title.isNotEmpty) {
    if (title.toLowerCase().startsWith('base64:')) {
      final decoded = tryDecodeBase64Text(title.substring(7).trim());
      if (decoded != null && decoded.trim().isNotEmpty) return decoded.trim();
    } else {
      return title;
    }
  }
  final disposition = lookup('content-disposition');
  if (disposition != null) {
    final star = RegExp(
      r"filename\*\s*=\s*[^']*'[^']*'([^;]+)",
      caseSensitive: false,
    ).firstMatch(disposition);
    final plain = RegExp(
      r'filename\s*=\s*"?([^";]+)"?',
      caseSensitive: false,
    ).firstMatch(disposition);
    var name = star?.group(1) ?? plain?.group(1);
    if (name != null) {
      name = Uri.decodeComponent(name.trim());
      name = name.replaceAll(
        RegExp(r'\.(yaml|yml|txt|conf)$', caseSensitive: false),
        '',
      );
      if (name.isNotEmpty) return name;
    }
  }
  return null;
}

/// 宽容 base64 解码为 UTF-8 文本：容忍 urlsafe、缺失 padding、换行。
String? tryDecodeBase64Text(String input) {
  var text = input.replaceAll(RegExp(r'\s+'), '');
  if (text.isEmpty) return null;
  text = text.replaceAll('-', '+').replaceAll('_', '/');
  final remainder = text.length % 4;
  if (remainder == 1) return null;
  if (remainder != 0) text = text.padRight(text.length + (4 - remainder), '=');
  try {
    return utf8.decode(base64.decode(text), allowMalformed: false);
  } catch (_) {
    return null;
  }
}

final _yamlTopKey = RegExp(r'^([A-Za-z0-9_-]+)\s*:');
final _uriScheme = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*)://');

bool _looksLikeClashYaml(String text) {
  var hasProxies = false;
  var hasGroups = false;
  var hasProviders = false;
  for (final line in text.split('\n')) {
    final match = _yamlTopKey.firstMatch(line);
    if (match == null) continue;
    switch (match.group(1)) {
      case 'proxies':
        hasProxies = true;
      case 'proxy-groups':
        hasGroups = true;
      case 'proxy-providers':
        hasProviders = true;
    }
  }
  return hasProxies || hasProviders || hasGroups;
}

bool _looksLikeUriList(String text) {
  var uriLines = 0;
  var otherLines = 0;
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    if (_uriScheme.hasMatch(line)) {
      uriLines++;
    } else {
      otherLines++;
    }
  }
  return uriLines > 0 && uriLines >= otherLines;
}

/// 解析订阅内容（自动识别三种格式）。
ParsedSubscription parseSubscription(String content) {
  final text = content.replaceAll('\r\n', '\n').trim();
  if (_looksLikeClashYaml(text)) return _parseYamlSubscription(text);
  if (_looksLikeUriList(text)) {
    return _parseUriList(text, SubscriptionFormat.plainUriList);
  }
  final decoded = tryDecodeBase64Text(text);
  if (decoded != null) {
    final inner = decoded.replaceAll('\r\n', '\n').trim();
    if (_looksLikeClashYaml(inner)) return _parseYamlSubscription(inner);
    if (_looksLikeUriList(inner)) {
      return _parseUriList(inner, SubscriptionFormat.base64UriList);
    }
  }
  // 兜底：按 URI 列表逐行尝试（可能只有一条、或带杂行）。
  return _parseUriList(text, SubscriptionFormat.plainUriList);
}

ParsedSubscription _parseYamlSubscription(String yaml) {
  final nodes = extractYamlNodes(yaml);
  final groups = extractYamlGroups(yaml);
  final hasProviders = yaml
      .split('\n')
      .any(
        (line) => _yamlTopKey.firstMatch(line)?.group(1) == 'proxy-providers',
      );
  return ParsedSubscription(
    format: SubscriptionFormat.clashYaml,
    rawContent: yaml,
    nodes: nodes,
    groups: groups,
    skippedCount: 0,
    skippedReasons: const [],
    hasProxyProviders: hasProviders,
  );
}

ParsedSubscription _parseUriList(String text, SubscriptionFormat format) {
  final proxies = <Map<String, Object?>>[];
  final reasons = <String>[];
  final usedNames = <String>{};
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final scheme = _uriScheme.firstMatch(line)?.group(1)?.toLowerCase();
    if (scheme == null) {
      reasons.add('非 URI 行已跳过');
      continue;
    }
    try {
      final proxy = parseProxyUri(line);
      if (proxy == null) {
        reasons.add('$scheme 暂不支持');
        continue;
      }
      // 节点名去重（Clash 要求唯一）。
      var name = proxy['name']! as String;
      if (usedNames.contains(name)) {
        var suffix = 2;
        while (usedNames.contains('$name #$suffix')) {
          suffix++;
        }
        name = '$name #$suffix';
        proxy['name'] = name;
      }
      usedNames.add(name);
      proxies.add(proxy);
    } on FormatException catch (e) {
      reasons.add('$scheme 解析失败：${e.message}');
    } catch (_) {
      reasons.add('$scheme 解析失败');
    }
  }
  final nodes = [
    for (final proxy in proxies)
      ProxyNodeInfo(
        name: proxy['name']! as String,
        type: proxy['type']! as String,
      ),
  ];
  final names = [for (final node in nodes) node.name];
  return ParsedSubscription(
    format: format,
    rawContent: text,
    nodes: nodes,
    groups: nodes.isEmpty
        ? const []
        : [
            ProxyGroupInfo(
              name: selectGroupName,
              type: 'select',
              members: [autoTestGroupName, ...names],
            ),
            ProxyGroupInfo(
              name: autoTestGroupName,
              type: 'url-test',
              members: names,
            ),
          ],
    skippedCount: reasons.length,
    skippedReasons: reasons,
    proxies: proxies,
  );
}

const selectGroupName = '节点选择';
const autoTestGroupName = '自动测速';
const delayTestUrl = 'https://www.gstatic.com/generate_204';

// ---------------------------------------------------------------------------
// YAML 轻量提取（只取 name/type 与分组成员，不做完整 YAML 解析）
// ---------------------------------------------------------------------------

String _unquoteYamlScalar(String value) {
  var text = value.trim();
  // 去掉行尾注释（未加引号时）。
  if (!text.startsWith('"') && !text.startsWith("'")) {
    final hash = text.indexOf(' #');
    if (hash >= 0) text = text.substring(0, hash).trim();
  }
  if (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
    try {
      return jsonDecode(text) as String;
    } catch (_) {
      return text.substring(1, text.length - 1);
    }
  }
  if (text.length >= 2 && text.startsWith("'") && text.endsWith("'")) {
    return text.substring(1, text.length - 1).replaceAll("''", "'");
  }
  return text;
}

/// 取出顶层 [section] 的行区间（不含顶层键行本身）。
List<String> _yamlSectionLines(String yaml, String section) {
  final lines = yaml.split('\n');
  final result = <String>[];
  var inside = false;
  for (final line in lines) {
    final top = _yamlTopKey.firstMatch(line);
    if (top != null) {
      inside = top.group(1) == section;
      continue;
    }
    if (inside) result.add(line);
  }
  return result;
}

/// 把 section 行按列表项切分：每项是若干行，第一行含 `- `。
List<List<String>> _yamlListItems(List<String> lines) {
  final items = <List<String>>[];
  int? itemIndent;
  for (final line in lines) {
    if (line.trim().isEmpty) continue;
    final indent = line.length - line.trimLeft().length;
    final trimmed = line.trimLeft();
    final isItem = trimmed == '-' || trimmed.startsWith('- ');
    if (isItem && (itemIndent == null || indent <= itemIndent)) {
      itemIndent = indent;
      items.add([line]);
    } else if (items.isNotEmpty) {
      items.last.add(line);
    }
  }
  return items;
}

/// 从一个列表项里提取标量键（name/type 等），兼容 block 与 flow 写法。
String? _yamlItemScalar(List<String> item, String key) {
  for (final line in item) {
    final trimmed = line.trimLeft().replaceFirst(RegExp(r'^-\s+'), '');
    final match = RegExp(
      '^${RegExp.escape(key)}\\s*:\\s*(.+)\$',
    ).firstMatch(trimmed);
    if (match != null) {
      final value = match.group(1)!.trim();
      // block 写法下值为空或为嵌套结构时不算标量。
      if (value.isEmpty || value == '|' || value == '>') return null;
      return _unquoteYamlScalar(value);
    }
    // flow 写法：- {name: X, type: ss, ...}
    if (trimmed.startsWith('{')) {
      final flow = RegExp(
        '(?:^|[,{])\\s*${RegExp.escape(key)}\\s*:\\s*("(?:[^"\\\\]|\\\\.)*"|\'[^\']*\'|[^,}]+)',
      ).firstMatch(trimmed);
      if (flow != null) return _unquoteYamlScalar(flow.group(1)!.trim());
    }
  }
  return null;
}

List<ProxyNodeInfo> extractYamlNodes(String yaml) {
  final items = _yamlListItems(_yamlSectionLines(yaml, 'proxies'));
  final nodes = <ProxyNodeInfo>[];
  final seen = <String>{};
  for (final item in items) {
    final name = _yamlItemScalar(item, 'name');
    if (name == null || name.isEmpty || !seen.add(name)) continue;
    nodes.add(
      ProxyNodeInfo(name: name, type: _yamlItemScalar(item, 'type') ?? ''),
    );
  }
  return nodes;
}

List<ProxyGroupInfo> extractYamlGroups(String yaml) {
  final items = _yamlListItems(_yamlSectionLines(yaml, 'proxy-groups'));
  final groups = <ProxyGroupInfo>[];
  for (final item in items) {
    final name = _yamlItemScalar(item, 'name');
    if (name == null || name.isEmpty) continue;
    final members = <String>[];
    var usesProviders = false;
    var inProxies = false;
    int? proxiesIndent;
    for (final line in item) {
      final trimmed = line.trimLeft();
      final indent = line.length - trimmed.length;
      final body = trimmed.replaceFirst(RegExp(r'^-\s+'), '');
      if (RegExp(r'^use\s*:').hasMatch(body)) usesProviders = true;
      final keyMatch = RegExp(r'^proxies\s*:\s*(.*)$').firstMatch(body);
      if (keyMatch != null) {
        final inline = keyMatch.group(1)!.trim();
        if (inline.startsWith('[')) {
          for (final part
              in inline.replaceAll(RegExp(r'^\[|\]$'), '').split(',')) {
            final member = _unquoteYamlScalar(part);
            if (member.isNotEmpty) members.add(member);
          }
          inProxies = false;
        } else {
          inProxies = true;
          proxiesIndent = indent;
        }
        continue;
      }
      if (inProxies) {
        if (trimmed == '-' || trimmed.startsWith('- ')) {
          final member = _unquoteYamlScalar(
            trimmed.replaceFirst(RegExp(r'^-\s*'), ''),
          );
          if (member.isNotEmpty) members.add(member);
        } else if (proxiesIndent != null && indent <= proxiesIndent) {
          inProxies = false;
        }
      }
    }
    groups.add(
      ProxyGroupInfo(
        name: name,
        type: _yamlItemScalar(item, 'type') ?? 'select',
        members: members,
        usesProviders: usesProviders,
      ),
    );
  }
  return groups;
}

// ---------------------------------------------------------------------------
// URI 解析 → Mihomo proxies 配置项
// ---------------------------------------------------------------------------

String _decode(String value) {
  try {
    return Uri.decodeComponent(value);
  } catch (_) {
    return value;
  }
}

bool _truthy(String? value) =>
    value != null && const {'1', 'true', 'yes'}.contains(value.toLowerCase());

class _UriParts {
  _UriParts(this.uri)
    : params = uri.queryParameters,
      name = _decode(uri.fragment).trim();
  final Uri uri;
  final Map<String, String> params;
  final String name;

  String get host => uri.host;
  // uri.port 对已知 scheme 返回默认端口（hasPort 对显式默认端口为 false）。
  int get port => uri.port;
  String get userInfo => _decode(uri.userInfo);

  String param(List<String> keys, [String fallback = '']) {
    for (final key in keys) {
      final value = params[key];
      if (value != null && value.isNotEmpty) return value;
    }
    return fallback;
  }

  bool flag(List<String> keys) => keys.any((key) => _truthy(params[key]));

  String displayName(String fallback) => name.isEmpty ? fallback : name;

  void requireHostPort() {
    if (host.isEmpty || port <= 0 || port > 65535) {
      throw const FormatException('缺少有效 server/port');
    }
  }
}

/// 解析单条节点 URI，返回 Mihomo proxies 配置项；不支持的协议返回 null，
/// 格式错误抛 [FormatException]（消息不含凭据）。
Map<String, Object?>? parseProxyUri(String line) {
  final scheme = _uriScheme.firstMatch(line.trim())?.group(1)?.toLowerCase();
  if (scheme == null) throw const FormatException('不是 URI');
  final text = line.trim();
  return switch (scheme) {
    'ss' => _parseSs(text),
    'ssr' => _parseSsr(text),
    'vmess' => _parseVmess(text),
    'vless' => _parseVless(text),
    'trojan' => _parseTrojan(text),
    'hysteria' || 'hy' => _parseHysteria(text),
    'hysteria2' || 'hy2' => _parseHysteria2(text),
    'tuic' => _parseTuic(text),
    'wireguard' || 'wg' => _parseWireGuard(text),
    'socks5' || 'socks' => _parseSocks(text),
    'http' || 'https' => _parseHttp(text, tls: scheme == 'https'),
    'anytls' => _parseAnyTls(text),
    'snell' => _parseSnell(text),
    'naive' || 'naive+https' || 'naive+quic' => _parseNaive(text),
    _ => null,
  };
}

Uri _parseUri(String text) {
  final uri = Uri.tryParse(text);
  if (uri == null) throw const FormatException('URI 格式错误');
  return uri;
}

/// 通用传输层/TLS 参数（vless/vmess/trojan 共用）。
void _applyTransport(Map<String, Object?> proxy, _UriParts parts) {
  final params = parts.params;
  final network = parts.param(['type', 'network'], 'tcp').toLowerCase();
  final host = parts.param(['host']);
  final path = parts.param(['path'], '/');
  switch (network) {
    case 'ws':
      proxy['network'] = 'ws';
      proxy['ws-opts'] = {
        'path': path,
        if (host.isNotEmpty) 'headers': {'Host': host},
        if (parts.param(['maxEarlyData']).isNotEmpty)
          'max-early-data': int.tryParse(parts.param(['maxEarlyData'])) ?? 0,
        if (parts.param(['earlyDataHeaderName']).isNotEmpty)
          'early-data-header-name': parts.param(['earlyDataHeaderName']),
      };
    case 'grpc':
      proxy['network'] = 'grpc';
      proxy['grpc-opts'] = {
        'grpc-service-name': parts.param(['serviceName', 'service_name']),
      };
    case 'xhttp' || 'splithttp':
      proxy['network'] = 'xhttp';
      proxy['xhttp-opts'] = {
        'path': path,
        if (host.isNotEmpty) 'host': host,
        'mode': parts.param(['mode'], 'auto'),
      };
    case 'http':
      proxy['network'] = 'http';
      proxy['http-opts'] = {
        'method': 'GET',
        'path': [path],
        if (host.isNotEmpty)
          'headers': {
            'Host': [host],
          },
      };
    case 'h2':
      proxy['network'] = 'h2';
      proxy['h2-opts'] = {
        'path': path,
        if (host.isNotEmpty) 'host': [host],
      };
    case 'tcp':
      if (parts.param(['headerType']) == 'http') {
        proxy['network'] = 'http';
        proxy['http-opts'] = {
          'method': 'GET',
          'path': [path],
          if (host.isNotEmpty)
            'headers': {
              'Host': [host],
            },
        };
      }
    default:
      proxy['network'] = network;
  }
  if (params.containsKey('alpn')) {
    proxy['alpn'] = params['alpn']!
        .split(',')
        .where((e) => e.isNotEmpty)
        .toList();
  }
}

void _applyTlsCommon(
  Map<String, Object?> proxy,
  _UriParts parts, {
  required bool tls,
}) {
  if (tls) proxy['tls'] = true;
  final sni = parts.param(['sni', 'peer', 'servername', 'serverName']);
  if (sni.isNotEmpty) proxy['servername'] = sni;
  if (parts.flag([
    'allowInsecure',
    'insecure',
    'allow_insecure',
    'skip-cert-verify',
  ])) {
    proxy['skip-cert-verify'] = true;
  }
  final fingerprint = parts.param(['fp', 'fingerprint', 'client-fingerprint']);
  if (fingerprint.isNotEmpty) proxy['client-fingerprint'] = fingerprint;
}

Map<String, Object?> _parseSs(String text) {
  // SIP002: ss://base64(method:password)@host:port/?plugin=...#name
  // 明文:   ss://method:password@host:port#name
  // 旧版:   ss://base64(method:password@host:port)#name
  // 旧版 ss://base64(...) 不能先过 Uri.parse：host 会被小写化，破坏 base64。
  final rawBody = text.substring(5).split('#').first.split('?').first;
  final isLegacy = !rawBody.contains('@');
  final uri = _parseUri(text);
  final parts = _UriParts(uri);
  String method;
  String password;
  String host;
  int port;
  if (!isLegacy && uri.host.isNotEmpty) {
    host = uri.host;
    port = parts.port;
    final userInfo = parts.userInfo;
    final colon = userInfo.indexOf(':');
    if (colon > 0) {
      method = userInfo.substring(0, colon);
      password = userInfo.substring(colon + 1);
    } else {
      final decoded = tryDecodeBase64Text(userInfo);
      final split = decoded?.indexOf(':') ?? -1;
      if (decoded == null || split <= 0) {
        throw const FormatException('ss 凭据无法解码');
      }
      method = decoded.substring(0, split);
      password = decoded.substring(split + 1);
    }
  } else {
    // 旧版整体 base64（fragment 为名称）。
    final body = text.substring(5).split('#').first.split('?').first;
    final decoded = tryDecodeBase64Text(_decode(body));
    if (decoded == null) throw const FormatException('ss 旧版格式无法解码');
    final inner = _parseUri('ss://$decoded');
    final innerParts = _UriParts(inner);
    host = inner.host;
    port = innerParts.port;
    final userInfo = innerParts.userInfo;
    final colon = userInfo.indexOf(':');
    if (colon <= 0) throw const FormatException('ss 凭据不完整');
    method = userInfo.substring(0, colon);
    password = userInfo.substring(colon + 1);
  }
  if (host.isEmpty || port <= 0) {
    throw const FormatException('缺少有效 server/port');
  }
  final proxy = <String, Object?>{
    'name': parts.displayName('$host:$port'),
    'type': 'ss',
    'server': host,
    'port': port,
    'cipher': method,
    'password': password,
    'udp': true,
  };
  final plugin = parts.param(['plugin']);
  if (plugin.isNotEmpty) {
    final segments = plugin.split(';');
    final pluginName = segments.first;
    final options = <String, Object?>{};
    for (final segment in segments.skip(1)) {
      final eq = segment.indexOf('=');
      if (eq > 0) {
        options[segment.substring(0, eq)] = segment.substring(eq + 1);
      } else if (segment.isNotEmpty) {
        options[segment] = true;
      }
    }
    if (pluginName.contains('obfs')) {
      proxy['plugin'] = 'obfs';
      proxy['plugin-opts'] = {
        'mode': options['obfs'] ?? 'http',
        if (options['obfs-host'] != null) 'host': options['obfs-host'],
      };
    } else if (pluginName.contains('v2ray')) {
      proxy['plugin'] = 'v2ray-plugin';
      proxy['plugin-opts'] = {
        'mode': options['mode'] ?? 'websocket',
        if (options.containsKey('tls')) 'tls': true,
        if (options['host'] != null) 'host': options['host'],
        if (options['path'] != null) 'path': options['path'],
        if (options.containsKey('mux')) 'mux': options['mux'] != '0',
      };
    } else {
      proxy['plugin'] = pluginName;
      if (options.isNotEmpty) proxy['plugin-opts'] = options;
    }
  }
  return proxy;
}

Map<String, Object?> _parseSsr(String text) {
  final body = text.substring(6).split('#').first;
  final decoded = tryDecodeBase64Text(_decode(body));
  if (decoded == null) throw const FormatException('ssr 无法解码');
  final queryIndex = decoded.indexOf('/?');
  final main = queryIndex >= 0 ? decoded.substring(0, queryIndex) : decoded;
  final query = queryIndex >= 0 ? decoded.substring(queryIndex + 2) : '';
  final fields = main.split(':');
  if (fields.length < 6) throw const FormatException('ssr 字段不完整');
  // host 可能含冒号（IPv6 时 ssr 规范要求方括号，这里按尾部 5 段切分）。
  final password = tryDecodeBase64Text(fields.last) ?? '';
  final obfs = fields[fields.length - 2];
  final method = fields[fields.length - 3];
  final protocol = fields[fields.length - 4];
  final port = int.tryParse(fields[fields.length - 5]) ?? 0;
  final host = fields.sublist(0, fields.length - 5).join(':');
  if (host.isEmpty || port <= 0) {
    throw const FormatException('缺少有效 server/port');
  }
  final params = Uri.splitQueryString(query);
  String paramText(String key) => tryDecodeBase64Text(params[key] ?? '') ?? '';
  final name = paramText('remarks');
  return {
    'name': name.isEmpty ? '$host:$port' : name,
    'type': 'ssr',
    'server': host,
    'port': port,
    'cipher': method,
    'password': password,
    'protocol': protocol,
    if (paramText('protoparam').isNotEmpty)
      'protocol-param': paramText('protoparam'),
    'obfs': obfs,
    if (paramText('obfsparam').isNotEmpty) 'obfs-param': paramText('obfsparam'),
    'udp': true,
  };
}

Map<String, Object?> _parseVmess(String text) {
  final body = text.substring(8);
  // 新式 vmess://uuid@host:port?...#name（带 @ 且非纯 base64）
  if (body.contains('@')) {
    final parts = _UriParts(_parseUri(text));
    parts.requireHostPort();
    final security = parts.param(['security'], 'auto');
    final tls =
        parts.param(['security']) == 'tls' ||
        parts.flag(['tls']) ||
        parts.param(['tls']) == 'tls';
    final proxy = <String, Object?>{
      'name': parts.displayName('${parts.host}:${parts.port}'),
      'type': 'vmess',
      'server': parts.host,
      'port': parts.port,
      'uuid': parts.userInfo,
      'alterId': int.tryParse(parts.param(['alterId', 'aid'], '0')) ?? 0,
      'cipher': const {'tls', 'none', ''}.contains(security)
          ? 'auto'
          : security,
      'udp': true,
    };
    _applyTransport(proxy, parts);
    _applyTlsCommon(proxy, parts, tls: tls);
    return proxy;
  }
  // 经典 vmess://base64(json)
  final decoded = tryDecodeBase64Text(_decode(body.split('#').first));
  if (decoded == null) throw const FormatException('vmess 无法解码');
  final Object? json;
  try {
    json = jsonDecode(decoded);
  } catch (_) {
    throw const FormatException('vmess JSON 格式错误');
  }
  if (json is! Map) throw const FormatException('vmess JSON 格式错误');
  final map = json;
  String str(String key, [String fallback = '']) =>
      map[key]?.toString() ?? fallback;
  final host = str('add');
  final port = int.tryParse(str('port')) ?? 0;
  if (host.isEmpty || port <= 0) {
    throw const FormatException('缺少有效 server/port');
  }
  final network = str('net', 'tcp').toLowerCase();
  final proxy = <String, Object?>{
    'name': str('ps').isEmpty ? '$host:$port' : str('ps'),
    'type': 'vmess',
    'server': host,
    'port': port,
    'uuid': str('id'),
    'alterId': int.tryParse(str('aid', '0')) ?? 0,
    'cipher': str('scy', 'auto').isEmpty ? 'auto' : str('scy', 'auto'),
    'udp': true,
  };
  final tls = str('tls') == 'tls';
  if (tls) proxy['tls'] = true;
  final sni = str('sni').isNotEmpty ? str('sni') : str('host');
  if (tls && sni.isNotEmpty) proxy['servername'] = sni;
  if (str('fp').isNotEmpty) proxy['client-fingerprint'] = str('fp');
  if (str('alpn').isNotEmpty) {
    proxy['alpn'] = str('alpn').split(',').where((e) => e.isNotEmpty).toList();
  }
  final path = str('path', '/').isEmpty ? '/' : str('path', '/');
  switch (network) {
    case 'ws':
      proxy['network'] = 'ws';
      proxy['ws-opts'] = {
        'path': path,
        if (str('host').isNotEmpty) 'headers': {'Host': str('host')},
      };
    case 'grpc':
      proxy['network'] = 'grpc';
      proxy['grpc-opts'] = {'grpc-service-name': str('path')};
    case 'h2':
      proxy['network'] = 'h2';
      proxy['h2-opts'] = {
        'path': path,
        if (str('host').isNotEmpty) 'host': [str('host')],
      };
    case 'http':
      proxy['network'] = 'http';
      proxy['http-opts'] = {
        'method': 'GET',
        'path': [path],
        if (str('host').isNotEmpty)
          'headers': {
            'Host': [str('host')],
          },
      };
    case 'tcp':
      if (str('type') == 'http') {
        proxy['network'] = 'http';
        proxy['http-opts'] = {
          'method': 'GET',
          'path': [path],
          if (str('host').isNotEmpty)
            'headers': {
              'Host': [str('host')],
            },
        };
      }
    default:
      proxy['network'] = network;
  }
  return proxy;
}

Map<String, Object?> _parseVless(String text) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final security = parts.param(['security'], 'none').toLowerCase();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'vless',
    'server': parts.host,
    'port': parts.port,
    'uuid': parts.userInfo,
    'udp': true,
  };
  final flow = parts.param(['flow']);
  if (flow.isNotEmpty) proxy['flow'] = flow;
  final encryption = parts.param(['encryption']);
  if (encryption.isNotEmpty && encryption != 'none') {
    proxy['encryption'] = encryption;
  }
  _applyTransport(proxy, parts);
  _applyTlsCommon(
    proxy,
    parts,
    tls: security == 'tls' || security == 'reality',
  );
  if (security == 'reality') {
    proxy['reality-opts'] = {
      'public-key': parts.param(['pbk', 'public-key', 'publicKey']),
      if (parts.param(['sid', 'short-id', 'shortId']).isNotEmpty)
        'short-id': parts.param(['sid', 'short-id', 'shortId']),
    };
    if (proxy['client-fingerprint'] == null) {
      proxy['client-fingerprint'] = 'chrome';
    }
  }
  return proxy;
}

Map<String, Object?> _parseTrojan(String text) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'trojan',
    'server': parts.host,
    'port': parts.port,
    'password': parts.userInfo,
    'udp': true,
  };
  _applyTransport(proxy, parts);
  _applyTlsCommon(proxy, parts, tls: true);
  // trojan 的 sni 在 Mihomo 中字段名也是 sni。
  final servername = proxy.remove('servername');
  if (servername != null) proxy['sni'] = servername;
  return proxy;
}

Map<String, Object?> _parseHysteria(String text) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'hysteria',
    'server': parts.host,
    'port': parts.port,
    'udp': true,
  };
  final auth = parts.param(['auth', 'auth_str', 'auth-str']);
  if (auth.isNotEmpty) proxy['auth-str'] = auth;
  final up = parts.param(['upmbps', 'up']);
  final down = parts.param(['downmbps', 'down']);
  if (up.isNotEmpty) proxy['up'] = '$up Mbps';
  if (down.isNotEmpty) proxy['down'] = '$down Mbps';
  final obfs = parts.param(['obfs']);
  if (obfs.isNotEmpty) proxy['obfs'] = obfs;
  final protocol = parts.param(['protocol']);
  if (protocol.isNotEmpty) proxy['protocol'] = protocol;
  final ports = parts.param(['mport', 'ports']);
  if (ports.isNotEmpty) proxy['ports'] = ports;
  _applyTlsCommon(proxy, parts, tls: false);
  final servername = proxy.remove('servername');
  if (servername != null) proxy['sni'] = servername;
  final alpn = parts.param(['alpn']);
  if (alpn.isNotEmpty) {
    proxy['alpn'] = alpn.split(',').where((e) => e.isNotEmpty).toList();
  }
  return proxy;
}

Map<String, Object?> _parseHysteria2(String text) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'hysteria2',
    'server': parts.host,
    'port': parts.port,
    'password': parts.userInfo,
    'udp': true,
  };
  final obfs = parts.param(['obfs']);
  if (obfs.isNotEmpty) {
    proxy['obfs'] = obfs;
    final obfsPassword = parts.param(['obfs-password', 'obfs_password']);
    if (obfsPassword.isNotEmpty) proxy['obfs-password'] = obfsPassword;
  }
  final up = parts.param(['up']);
  final down = parts.param(['down']);
  if (up.isNotEmpty) proxy['up'] = up.contains(' ') ? up : '$up Mbps';
  if (down.isNotEmpty) proxy['down'] = down.contains(' ') ? down : '$down Mbps';
  final ports = parts.param(['mport', 'ports']);
  if (ports.isNotEmpty) proxy['ports'] = ports;
  final pin = parts.param(['pinSHA256', 'pin-sha256']);
  if (pin.isNotEmpty) proxy['fingerprint'] = pin;
  _applyTlsCommon(proxy, parts, tls: false);
  final servername = proxy.remove('servername');
  if (servername != null) proxy['sni'] = servername;
  proxy.remove('client-fingerprint');
  return proxy;
}

Map<String, Object?> _parseTuic(String text) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final userInfo = parts.userInfo;
  final colon = userInfo.indexOf(':');
  if (colon <= 0) throw const FormatException('tuic 缺少 uuid/password');
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'tuic',
    'server': parts.host,
    'port': parts.port,
    'uuid': userInfo.substring(0, colon),
    'password': userInfo.substring(colon + 1),
    'udp': true,
  };
  final congestion = parts.param([
    'congestion_control',
    'congestion-controller',
    'congestionControl',
  ]);
  if (congestion.isNotEmpty) proxy['congestion-controller'] = congestion;
  final relayMode = parts.param(['udp_relay_mode', 'udp-relay-mode']);
  if (relayMode.isNotEmpty) proxy['udp-relay-mode'] = relayMode;
  final alpn = parts.param(['alpn'], 'h3');
  proxy['alpn'] = alpn.split(',').where((e) => e.isNotEmpty).toList();
  if (parts.flag(['reduce_rtt', 'reduce-rtt'])) proxy['reduce-rtt'] = true;
  if (parts.flag(['disable_sni', 'disable-sni'])) proxy['disable-sni'] = true;
  _applyTlsCommon(proxy, parts, tls: false);
  final servername = proxy.remove('servername');
  if (servername != null) proxy['sni'] = servername;
  proxy.remove('client-fingerprint');
  return proxy;
}

Map<String, Object?> _parseWireGuard(String text) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'wireguard',
    'server': parts.host,
    'port': parts.port,
    'private-key': parts.userInfo,
    'public-key': parts.param(['publickey', 'public-key', 'publicKey']),
    'udp': true,
  };
  final preshared = parts.param([
    'presharedkey',
    'pre-shared-key',
    'preshared-key',
  ]);
  if (preshared.isNotEmpty) proxy['pre-shared-key'] = preshared;
  // address 形如 10.0.0.2/32,fd00::2/128
  final address = parts.param(['address', 'ip']);
  for (final item in address.split(',')) {
    final value = item.trim();
    if (value.isEmpty) continue;
    if (value.contains(':')) {
      proxy['ipv6'] = value;
    } else {
      proxy['ip'] = value;
    }
  }
  final mtu = int.tryParse(parts.param(['mtu']));
  if (mtu != null) proxy['mtu'] = mtu;
  final reserved = parts.param(['reserved']);
  if (reserved.isNotEmpty) {
    proxy['reserved'] = reserved
        .split(RegExp(r'[,/]'))
        .map((e) => int.tryParse(e.trim()))
        .whereType<int>()
        .toList();
  }
  final allowed = parts.param(['allowed-ips', 'allowed_ips']);
  if (allowed.isNotEmpty) {
    proxy['allowed-ips'] = allowed
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }
  return proxy;
}

Map<String, Object?> _parseSocks(String text) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'socks5',
    'server': parts.host,
    'port': parts.port,
    'udp': true,
  };
  final userInfo = parts.userInfo;
  if (userInfo.isNotEmpty) {
    final colon = userInfo.indexOf(':');
    if (colon > 0) {
      proxy['username'] = userInfo.substring(0, colon);
      proxy['password'] = userInfo.substring(colon + 1);
    } else {
      proxy['username'] = userInfo;
    }
  }
  if (parts.flag(['tls'])) proxy['tls'] = true;
  if (parts.flag(['allowInsecure', 'insecure'])) {
    proxy['skip-cert-verify'] = true;
  }
  return proxy;
}

Map<String, Object?> _parseHttp(String text, {required bool tls}) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'http',
    'server': parts.host,
    'port': parts.port,
  };
  if (tls) proxy['tls'] = true;
  final userInfo = parts.userInfo;
  if (userInfo.isNotEmpty) {
    final colon = userInfo.indexOf(':');
    if (colon > 0) {
      proxy['username'] = userInfo.substring(0, colon);
      proxy['password'] = userInfo.substring(colon + 1);
    } else {
      proxy['username'] = userInfo;
    }
  }
  final sni = parts.param(['sni']);
  if (sni.isNotEmpty) proxy['sni'] = sni;
  if (parts.flag(['allowInsecure', 'insecure'])) {
    proxy['skip-cert-verify'] = true;
  }
  return proxy;
}

Map<String, Object?> _parseAnyTls(String text) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'anytls',
    'server': parts.host,
    'port': parts.port,
    'password': parts.userInfo,
    'udp': true,
  };
  _applyTlsCommon(proxy, parts, tls: false);
  final servername = proxy.remove('servername');
  if (servername != null) proxy['sni'] = servername;
  final alpn = parts.param(['alpn']);
  if (alpn.isNotEmpty) {
    proxy['alpn'] = alpn.split(',').where((e) => e.isNotEmpty).toList();
  }
  return proxy;
}

Map<String, Object?> _parseSnell(String text) {
  final parts = _UriParts(_parseUri(text));
  parts.requireHostPort();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'snell',
    'server': parts.host,
    'port': parts.port,
    'psk': parts.userInfo,
    'udp': true,
  };
  final version = int.tryParse(parts.param(['version'], '4'));
  if (version != null) proxy['version'] = version;
  final obfs = parts.param(['obfs']);
  if (obfs.isNotEmpty) {
    proxy['obfs-opts'] = {
      'mode': obfs,
      if (parts.param(['obfs-host', 'obfs_host']).isNotEmpty)
        'host': parts.param(['obfs-host', 'obfs_host']),
    };
  }
  return proxy;
}

Map<String, Object?> _parseNaive(String text) {
  // naive+https://user:pass@host:port 需先把 scheme 换成 https 才能用 Uri 解析。
  final normalized = text.replaceFirst(
    RegExp(r'^naive(\+quic|\+https)?://', caseSensitive: false),
    'https://',
  );
  final parts = _UriParts(_parseUri(normalized));
  parts.requireHostPort();
  final proxy = <String, Object?>{
    'name': parts.displayName('${parts.host}:${parts.port}'),
    'type': 'naive',
    'server': parts.host,
    'port': parts.port,
    'udp': true,
  };
  final userInfo = parts.userInfo;
  final colon = userInfo.indexOf(':');
  if (colon > 0) {
    proxy['username'] = userInfo.substring(0, colon);
    proxy['password'] = userInfo.substring(colon + 1);
  } else if (userInfo.isNotEmpty) {
    proxy['username'] = userInfo;
  }
  final sni = parts.param(['sni']);
  if (sni.isNotEmpty) proxy['sni'] = sni;
  return proxy;
}

// ---------------------------------------------------------------------------
// 配置生成与注入
//
// 本地代理模式：核心只监听 127.0.0.1 mixed-port，不开 tun、不做系统 VPN，
// 退出 app 即失效。Dart 侧负责 mixed-port / bind-address / mode / dns /
// 默认分组与规则（URI 型）；原生侧可改 mixed-port（start 返回实际端口）。
// geodata（geoip.metadb / GeoSite.dat）随包内置、原生在核心启动前复制到
// 核心 home，GEOIP,CN 等规则不依赖核心联网下载；geo-auto-update 关。
// ---------------------------------------------------------------------------

Map<String, Object?> _dnsConfig() => {
  'enable': true,
  'ipv6': false,
  // 本地代理（无 tun）用 normal 模式：socks5h 远程域名由核心按此 dns
  // 解析/分流，避免 fake-ip 把假地址回给本地客户端。
  'enhanced-mode': 'normal',
  'default-nameserver': ['223.5.5.5', '119.29.29.29'],
  // 节点域名必须加密解析：明文 UDP 解析机场节点域名会被污染/劫持，
  // 表现为整批某地区节点延迟测试「失败」而 FlClash（DoH）正常
  // （2.2.1 真机美国 Vless 全灭）。与 FlClash baseline 一致用 DoH。
  'proxy-server-nameserver': [
    'https://dns.alidns.com/dns-query',
    'https://doh.pub/dns-query',
  ],
  'nameserver': [
    'https://dns.alidns.com/dns-query',
    'https://doh.pub/dns-query',
  ],
  'fallback': [
    'https://dns.google/dns-query',
    'https://cloudflare-dns.com/dns-query',
  ],
  'fallback-filter': {'geoip': true, 'geoip-code': 'CN'},
};

/// 本地代理模式强制关闭 tun（覆盖订阅自带 tun 配置）。
Map<String, Object?> _tunConfig() => {'enable': false};

/// URI 型订阅：生成完整 Mihomo 配置文本。
String buildClashConfig(
  List<Map<String, Object?>> proxies, {
  String mode = 'rule',
}) {
  final names = [for (final proxy in proxies) proxy['name']! as String];
  final config = <String, Object?>{
    'mixed-port': 7890,
    'allow-lan': false,
    'bind-address': '127.0.0.1',
    'mode': mode,
    'log-level': 'info',
    'ipv6': false,
    'unified-delay': true,
    'tcp-concurrent': true,
    'find-process-mode': 'off',
    // 内置 geodata 就位后不自动更新，避免核心后台联网拉取。
    'geo-auto-update': false,
    'profile': {'store-selected': true, 'store-fake-ip': true},
    'tun': _tunConfig(),
    'dns': _dnsConfig(),
    'proxies': proxies,
    'proxy-groups': [
      {
        'name': selectGroupName,
        'type': 'select',
        'proxies': [autoTestGroupName, 'DIRECT', ...names],
      },
      {
        'name': autoTestGroupName,
        'type': 'url-test',
        'url': delayTestUrl,
        'interval': 300,
        'tolerance': 50,
        'lazy': true,
        'proxies': names,
      },
    ],
    'rules': [
      'DOMAIN-SUFFIX,local,DIRECT',
      'IP-CIDR,127.0.0.0/8,DIRECT,no-resolve',
      'IP-CIDR,10.0.0.0/8,DIRECT,no-resolve',
      'IP-CIDR,172.16.0.0/12,DIRECT,no-resolve',
      'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve',
      'IP-CIDR,100.64.0.0/10,DIRECT,no-resolve',
      'IP-CIDR6,::1/128,DIRECT,no-resolve',
      'GEOIP,CN,DIRECT',
      'MATCH,$selectGroupName',
    ],
  };
  return emitYaml(config);
}

/// YAML 型订阅注入时移除并覆盖的顶层键。
const _injectedKeys = {
  'mixed-port',
  'port',
  'socks-port',
  'redir-port',
  'tproxy-port',
  'allow-lan',
  'bind-address',
  'mode',
  'log-level',
  'ipv6',
  'external-controller',
  'external-ui',
  'external-ui-url',
  'secret',
  'tun',
  'dns',
  'unified-delay',
  'tcp-concurrent',
  'find-process-mode',
  // geodata 随包内置就位：剥离订阅的下载源/自动更新设置，
  // 防止核心按订阅 geox-url 联网拉取或覆盖内置文件。
  'geox-url',
  'geodata-mode',
  'geodata-loader',
  'geosite-matcher',
  'geo-auto-update',
  'geo-update-interval',
};

/// 订阅自带 dns 且 enable: true 时原样保留（与 FlClash 一致：订阅
/// dns 启用时不覆盖，只清 listen，recipe 的 inbounds:false 已处理）。
/// 机场订阅的 dns 常带 proxy-server-nameserver / nameserver-policy
/// 等针对节点域名的解析策略，剥掉换成自备 dns 会让整批节点域名
/// 解析到错误地址、延迟测试全「失败」（2.2.1 美国 Vless 全灭）。
bool _subscriptionDnsEnabled(List<String> lines) {
  var inDns = false;
  for (final line in lines) {
    final top = _yamlTopKey.firstMatch(line);
    if (top != null) {
      inDns = top.group(1) == 'dns';
      // flow 风格 dns: {enable: true, ...}
      if (inDns && RegExp(r'enable:\s*true').hasMatch(line)) return true;
      continue;
    }
    if (inDns && RegExp(r'^\s+enable:\s*true\s*(#.*)?$').hasMatch(line)) {
      return true;
    }
  }
  return false;
}

/// YAML 型订阅：文本级移除 [_injectedKeys] 的顶层键及其块，
/// 再在文件头注入 Dart 侧的必要项；其余（proxies/proxy-groups/
/// proxy-providers/rules 等）原样保留。订阅 dns 已启用时保留不注入。
///
/// 已知限制：若订阅在被移除的块里定义了 YAML anchor 并在别处引用，
/// 注入后引用会失效（极少见）；flow 风格顶层映射（整文件 `{...}`）
/// 不支持，会原样返回仅前置注入块，可能产生重复键。
String injectClashConfig(String yaml, {String mode = 'rule'}) {
  final lines = yaml.replaceAll('\r\n', '\n').split('\n');
  final keepDns = _subscriptionDnsEnabled(lines);
  final injectedKeys = keepDns
      ? (_injectedKeys.toSet()..remove('dns'))
      : _injectedKeys;
  final kept = <String>[];
  var removing = false;
  for (final line in lines) {
    final top = _yamlTopKey.firstMatch(line);
    if (top != null) {
      removing = injectedKeys.contains(top.group(1));
      if (!removing) kept.add(line);
      continue;
    }
    if (removing) {
      final trimmed = line.trimLeft();
      // 块内容：缩进行、顶格列表项、空行都属于被移除的块。
      if (line.trim().isEmpty ||
          line.startsWith(' ') ||
          line.startsWith('\t') ||
          trimmed == '-' ||
          trimmed.startsWith('- ')) {
        continue;
      }
      // 顶格注释等：结束移除并保留该行。
      removing = false;
      kept.add(line);
    } else {
      kept.add(line);
    }
  }
  // 健康检查强制 lazy：订阅分组/provider 显式 lazy: false 时，核心
  // 保活期间每 interval 经全部节点发测速请求，退出 app 后仍周期
  // 消耗流量，且与手动测速并发抢节点让延迟数值跳动。核心默认
  // lazy 本就是 true（group/provider 解析 unwrap_or(true)），只需
  // 把显式 false 改掉；lazy 语义为分组被流量触达后才周期检查，
  // app 使用时自动选择照常工作，空闲退出后不再周期测速。
  // 全文替换：lazy 键在 Clash 配置里只出现在分组与 health-check
  // （含锚点模板），无其他语义。
  final lazyBody = kept
      .join('\n')
      .replaceAllMapped(
        RegExp(
          r'''(^|[\s{,])lazy(\s*:\s*)["']?false["']?(?=[\s,}\]#]|$)''',
          multiLine: true,
        ),
        (m) => '${m.group(1)}lazy: true',
      )
      // 健康检查/provider 更新间隔拉到一天：核心保活期间不在
      // 后台周期测速偷跑流量，手动测速照常。
      .replaceAllMapped(
        RegExp(r'(?<![-\w])interval(\s*:\s*)\d+'),
        (m) => 'interval${m.group(1)}86400',
      );
  final header = emitYaml({
    'mixed-port': 7890,
    'allow-lan': false,
    'bind-address': '127.0.0.1',
    'mode': mode,
    'log-level': 'info',
    'ipv6': false,
    'unified-delay': true,
    'tcp-concurrent': true,
    'find-process-mode': 'off',
    'geo-auto-update': false,
    'tun': _tunConfig(),
    if (!keepDns) 'dns': _dnsConfig(),
  });
  final body = lazyBody.trim();
  return '$header$body\n';
}

// ---------------------------------------------------------------------------
// YAML 序列化（只覆盖本文件生成的结构：Map/List/String/num/bool/null）
// ---------------------------------------------------------------------------

final _plainSafe = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.\-/]*$');
final _looksNumeric = RegExp(r'^-?(\d+\.?\d*|\.\d+)$');

String _yamlScalar(Object? value) {
  return switch (value) {
    null => 'null',
    bool b => b ? 'true' : 'false',
    num n => '$n',
    String s =>
      _plainSafe.hasMatch(s) &&
              !_looksNumeric.hasMatch(s) &&
              !const {
                'true',
                'false',
                'null',
                'yes',
                'no',
                'on',
                'off',
              }.contains(s.toLowerCase())
          ? s
          : jsonEncode(s),
    _ => jsonEncode('$value'),
  };
}

String emitYaml(Map<String, Object?> map) {
  final buffer = StringBuffer();
  _emitMap(buffer, map, 0);
  return buffer.toString();
}

void _emitMap(StringBuffer buffer, Map<String, Object?> map, int indent) {
  final pad = '  ' * indent;
  for (final entry in map.entries) {
    final value = entry.value;
    switch (value) {
      case Map<String, Object?> nested:
        if (nested.isEmpty) {
          buffer.writeln('$pad${entry.key}: {}');
        } else {
          buffer.writeln('$pad${entry.key}:');
          _emitMap(buffer, nested, indent + 1);
        }
      case List<Object?> list:
        if (list.isEmpty) {
          buffer.writeln('$pad${entry.key}: []');
        } else {
          buffer.writeln('$pad${entry.key}:');
          _emitList(buffer, list, indent + 1);
        }
      default:
        buffer.writeln('$pad${entry.key}: ${_yamlScalar(value)}');
    }
  }
}

void _emitList(StringBuffer buffer, List<Object?> list, int indent) {
  final pad = '  ' * indent;
  for (final item in list) {
    switch (item) {
      case Map<String, Object?> map:
        if (map.isEmpty) {
          buffer.writeln('$pad- {}');
        } else {
          // 第一键与 "- " 同行，其余键对齐缩进。
          final inner = StringBuffer();
          _emitMap(inner, map, indent + 1);
          final lines = inner.toString().split('\n');
          buffer.writeln('$pad- ${lines.first.trimLeft()}');
          for (final line in lines.skip(1)) {
            if (line.isNotEmpty) buffer.writeln(line);
          }
        }
      case List<Object?> nested:
        buffer.writeln('$pad-');
        _emitList(buffer, nested, indent + 1);
      default:
        buffer.writeln('$pad- ${_yamlScalar(item)}');
    }
  }
}
