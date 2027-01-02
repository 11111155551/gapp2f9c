import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show Factory;
import 'package:flutter/gestures.dart'
    show DragStartBehavior, OneSequenceGestureRecognizer;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart'
    show PlatformViewHitTestBehavior, ScrollCacheExtent;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import '../../android_exo_player.dart';
import '../../app_device.dart';
import '../../app_language.dart';
import '../../local_store.dart';
import '../cover_blur.dart';
import '../../models.dart' show Episode;
import '../player/episode_grid.dart';
import '../player/playback_sheets.dart'
    show SheetHeader, playerTheme, sheetTitle, showPlayerSheet;
import '../theme/app_theme.dart';
import '../theme/motion.dart' show TransitionFreeze;
import '../widgets/contained_slider.dart';
import '../../playback_preloader.dart' show preloadBufferReady;
import '../../scroll_activity.dart';
import '../../playback_session.dart' show videoDisplaySize;
import '../../vpn/subscription_manager.dart';
import '../widgets/page_header.dart';
import '../widgets/pull_refresh.dart';
import 'section_switcher.dart';

/// 动漫 / 漫画分区（2.0.12）。
///
/// 漫画：参考 Breeze v3.1.4 的界面做进分区——发现（搜索+分类+封面网格）、
/// 书架、历史，点封面进详情（标签/目录/开始阅读/收藏），阅读页竖向滚动
/// 并还原禁漫图片切片。数据源换成可直达的镜像 18comic.ink（旧地址
/// comic18j-fufi.com 会跳到 18comic.vip 并被 Cloudflare 验证挡住，
/// 这是 2.0.11 漫画进不去的原因），失败时自动换备用镜像。
/// 动漫：参考 Han1meViewer 的界面——搜索栏、分类标签、站点切换，
/// 下面是页内打开的站点列表，可直接点开播放。
/// 顶部仍是原有模块名 + 左上角分区箭头，不动原有布局。
class SectionPage extends StatelessWidget {
  const SectionPage({
    super.key,
    required this.store,
    required this.anime,
    this.onBackExit,
    this.subTab = 0,
    this.onSubTabChanged,
  });
  final LocalStore store;
  final bool anime;
  final VoidCallback? onBackExit;

  /// 共用底部导航（AppShell）当前选中的分区子页：
  /// 漫画 0发现 1云收藏 2收藏（本地）；动漫 0首页 1最新 2分类。
  final int subTab;
  final ValueChanged<int>? onSubTabChanged;

  @override
  Widget build(BuildContext context) {
    // 内置分区已在模块里卸载：分区什么也没有，可在模块「内置」重装。
    final installed = anime
        ? store.animeSectionInstalled
        : store.mangaSectionInstalled;
    if (!installed) {
      // 卸载后分区为空，但头顶标题+切换按钮保留，能切回其他分区。
      return Scaffold(
        body: SafeArea(
          top: false,
          bottom: false,
          child: Column(
            children: [
              PageHeader(
                title: tr(anime ? '动漫' : '漫画'),
                titleTrailing: const SectionArrow(),
              ),
              Expanded(
                child: Center(
                  child: Text(
                    tr(anime ? 'Hanime1 已卸载' : '禁漫天堂已卸载'),
                    style: Theme.of(context).textTheme.bodyLarge,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }
    return anime
        ? _AnimeSection(
            store: store,
            onBackExit: onBackExit,
            subTab: subTab,
            onSubTabChanged: onSubTabChanged,
          )
        : _MangaSection(
            store: store,
            onBackExit: onBackExit,
            subTab: subTab,
            onSubTabChanged: onSubTabChanged,
          );
  }
}

const _ua =
    'Mozilla/5.0 (Linux; Android 14; Mobile) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/131.0.0.0 Mobile Safari/537.36';

/// 动漫/漫画各一个连接池：封面/页面/阅读图复用长连接。
/// findProxy 按模块勾选分流（勾选走本地代理、未勾选 DIRECT、
/// 代理未开启恢复环境默认），见 VpnController.findProxyForModule。
HttpClient _moduleClient(String module) => HttpClient()
  ..connectionTimeout = const Duration(seconds: 15)
  ..idleTimeout = const Duration(seconds: 30)
  ..maxConnectionsPerHost = 8
  ..userAgent = _ua
  ..findProxy = (uri) => VpnController.instance.findProxyForModule(module, uri);

final _mangaClient = _moduleClient('manga');
final _animeClient = _moduleClient('anime');

/// 动漫播放分流：勾选动漫时播放流走本地代理，未勾选直连。
/// mpv（非 Android）按次设置 http-proxy；Android ExoPlayer 经
/// Media.extras['proxyModule'] 由 android_exo_player 把代理地址
/// 传给 Kotlin，ExoPlayerBridge 每次 open 按参数重置数据源代理。
Future<void> _applyAnimePlaybackProxy(Player player) async {
  final platform = player.platform;
  if (platform is NativePlayer) {
    final proxy = VpnController.instance.proxyUrlForModule('anime');
    try {
      await platform.setProperty('http-proxy', proxy ?? '');
    } catch (_) {}
  }
}

Media _animeMedia(String url, Map<String, String> headers) =>
    Media(url, httpHeaders: headers, extras: const {'proxyModule': 'anime'});

Future<String> _fetchHtml(
  String url, {
  String referer = 'https://18comic.ink/',
  String? cookie,
  String module = 'manga',
}) async {
  final client = module == 'anime' ? _animeClient : _mangaClient;
  final req = await client.getUrl(Uri.parse(url));
  req.headers.set(HttpHeaders.acceptLanguageHeader, 'zh-CN,zh;q=0.9');
  req.headers.set(HttpHeaders.refererHeader, referer);
  if (cookie != null && cookie.isNotEmpty) {
    req.headers.set(HttpHeaders.cookieHeader, cookie);
  }
  final resp = await req.close().timeout(const Duration(seconds: 12));
  final body = await resp
      .transform(utf8.decoder)
      .join()
      .timeout(const Duration(seconds: 12));
  if (resp.statusCode != 200 || body.contains('Just a moment')) {
    throw HttpException('HTTP ${resp.statusCode}', uri: Uri.parse(url));
  }
  return body;
}

/// 封面地址归一化：协议相对/相对路径/&amp; 转义/http 都修成可直达的 https。
String _normalizeCoverUrl(String raw) {
  var u = _unescape(raw.trim());
  if (u.startsWith('//')) u = 'https:$u';
  if (u.startsWith('/')) u = 'https://18comic.ink$u';
  if (u.startsWith('http://')) u = 'https://${u.substring(7)}';
  // 完整封面用 _3x4 版（Breeze 同款 3:4 竖版）；普通版是方图，
  // 放进竖框会上下留白边。已是 _3x4 的不重复加。
  u = u.replaceFirstMapped(
    RegExp(r'(/media/albums/\d+)\.jpg'),
    (m) => '${m.group(1)}_3x4.jpg',
  );
  return u;
}

/// 漫画封面 CDN 镜像域名：同一路径在各镜像都能取到。
/// 原域名直连不通（被墙/被限速）时逐个换镜像，哪个通记住哪个，
/// 下次封面直接走通的那个，不依赖开代理。
const _mangaCoverHosts = [
  // 阅读图同款图片域名（直连可达性最好，排最前）。
  'cdn-msp3.jmdanjonproxy.vip',
  'cdn-msp2.18comic.ink',
  'cdn-msp.18comic.ink',
  'cdn-msp2.18comic.vip',
  'cdn-msp.18comic.vip',
  'cdn-msp2.jmcomic.me',
  'cdn-msp.jmcomic.me',
  'cdn-msp.jmcomic1.me',
  'cdn-msp3.18comic.ink',
];

/// 已学到的能直连的封面域名（内存版，进程内生效）。
String? _learnedMangaCoverHost;

/// 按漫画 id 拼的备用封面地址（原地址过期/被防盗链挡时用）。
List<String> _fallbackCovers(String id) => [
  for (final host in _mangaCoverHosts)
    'https://$host/media/albums/${id}_3x4.jpg',
  'https://cdn-msp.18comic.ink/media/albums/$id.jpg',
];

/// 封面候选地址：原地址优先（已学域名排最前），失败后同路径
/// 换其他镜像域名逐个试。只对已知封面 CDN 域名做轮换。
List<String> _mangaCoverCandidates(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !_mangaCoverHosts.contains(uri.host)) return [url];
  final hosts = <String>[
    ?_learnedMangaCoverHost,
    uri.host,
    ..._mangaCoverHosts,
  ];
  final seen = <String>{};
  return [
    for (final host in hosts)
      if (seen.add(host)) uri.replace(host: host).toString(),
  ];
}

/// 漫画封面缓存键：去掉查询串/片段（签名参数每次抓取可能变，
/// 带参数做键会次次未命中、封面加载过还要再加载）。
String _mangaCoverKey(String raw) {
  final u = _normalizeCoverUrl(raw);
  final uri = Uri.tryParse(u);
  if (uri == null || uri.host.isEmpty) return u;
  return '${uri.scheme}://${uri.host}${uri.path}';
}

bool _looksLikeImage(Uint8List b) {
  if (b.length < 12) return false;
  // JPEG / PNG / GIF / WebP 魔数；CDN 返回的验证 HTML 不算图片，不能进缓存。
  if (b[0] == 0xFF && b[1] == 0xD8) return true;
  if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
    return true;
  }
  if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return true;
  if (b[0] == 0x52 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x46 &&
      b[8] == 0x57 &&
      b[9] == 0x45 &&
      b[10] == 0x42 &&
      b[11] == 0x50) {
    return true;
  }
  return false;
}

String _unescape(String s) {
  var out = s
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&#160;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#039;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>');
  // 数字实体 &#123; / &#x1F600; 一并解码，源站 meta 里常见。
  out = out.replaceAllMapped(RegExp(r'&#(x[0-9a-fA-F]+|\d+);'), (m) {
    final body = m.group(1)!;
    final code = body.startsWith('x')
        ? int.tryParse(body.substring(1), radix: 16)
        : int.tryParse(body);
    return code == null ? m.group(0)! : String.fromCharCode(code);
  });
  return out.replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// 头顶自动模糊封面开关（漫画/动漫与短剧共用同一状态）。
Widget _blurToggleButton(BuildContext context, LocalStore store) {
  if (!store.blurCoversButton) return const SizedBox.shrink();
  final blur = CoverBlurScope.of(context);
  if (blur == null) return const SizedBox.shrink();
  final on = blur.mode != CoverBlur.off;
  return IconButton(
    style: IconButton.styleFrom(
      padding: EdgeInsets.zero,
      minimumSize: const Size(40, 40),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
    ),
    tooltip: tr(on ? '显示封面' : '模糊封面'),
    icon: Icon(on ? Icons.visibility_off_outlined : Icons.visibility_outlined),
    onPressed: blur.onToggle,
  );
}

/// 模糊开关打开时把分区封面模糊掉。
Widget _maybeBlurCover(BuildContext context, Widget child) {
  if (!(CoverBlurScope.of(context)?.sectionBlurred ?? false)) return child;
  // 缓存模糊结果，滚动时不每帧重算模糊。
  return RepaintBoundary(
    child: ImageFiltered(
      imageFilter: ui.ImageFilter.blur(
        sigmaX: 10,
        sigmaY: 10,
        tileMode: ui.TileMode.clamp,
      ),
      child: child,
    ),
  );
}

// ---------------- 漫画（Breeze 式界面） ----------------

class _Comic {
  const _Comic(this.id, this.title, this.cover);
  final String id;
  final String title;
  final String cover;
  Map<String, String> toJson() => {'id': id, 'title': title, 'cover': cover};
  static _Comic fromJson(Map<String, dynamic> j) =>
      _Comic(j['id'] as String, j['title'] as String, j['cover'] as String);
}

/// 阅读进度：看到哪一话第几页，持久化，详情页可继续阅读。
class _ReadProgress {
  const _ReadProgress({
    required this.photoId,
    required this.chapter,
    required this.page,
    required this.pageCount,
    required this.updatedAt,
  });
  final String photoId;
  final int chapter; // 0-based 话序号
  final int page; // 0-based 页序号
  final int pageCount;
  final int updatedAt;
  String get label =>
      '第${chapter + 1}话 · 第${page + 1}${pageCount > 0 ? '/$pageCount' : ''}页';
  Map<String, Object> toJson() => {
    'photoId': photoId,
    'chapter': chapter,
    'page': page,
    'pageCount': pageCount,
    'updatedAt': updatedAt,
  };
  static _ReadProgress? fromJson(Object? j) {
    if (j is! Map) return null;
    final photoId = j['photoId'];
    if (photoId is! String || photoId.isEmpty) return null;
    int n(String k) => (j[k] as num?)?.toInt() ?? 0;
    return _ReadProgress(
      photoId: photoId,
      chapter: n('chapter'),
      page: n('page'),
      pageCount: n('pageCount'),
      updatedAt: n('updatedAt'),
    );
  }
}

Map<String, _ReadProgress> _readProgressMap(LocalStore store) {
  final raw = store.preferences.getString('manga_progress_v1');
  if (raw == null || raw.isEmpty) return {};
  try {
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final out = <String, _ReadProgress>{};
    for (final e in decoded.entries) {
      final v = _ReadProgress.fromJson(e.value);
      if (v != null) out[e.key] = v;
    }
    return out;
  } catch (_) {
    return {};
  }
}

/// 保存进度，并把这本漫画顶到阅读记录（书架）最前面。
Future<void> _saveReadProgress(
  LocalStore store,
  _Comic comic,
  _ReadProgress progress,
) async {
  final map = _readProgressMap(store)..[comic.id] = progress;
  await store.preferences.setString(
    'manga_progress_v1',
    jsonEncode({for (final e in map.entries) e.key: e.value.toJson()}),
  );
  final raw = store.preferences.getString('manga_history');
  var hist = <_Comic>[];
  if (raw != null && raw.isNotEmpty) {
    try {
      hist = (jsonDecode(raw) as List)
          .map((e) => _Comic.fromJson(e as Map<String, dynamic>))
          .where((e) => e.id != comic.id)
          .toList();
    } catch (_) {}
  }
  await store.preferences.setString(
    'manga_history',
    jsonEncode([comic, ...hist].take(60).map((e) => e.toJson()).toList()),
  );
}

const _mangaMirrors = [
  'https://18comic.ink',
  'https://jmcomic.me',
  'https://18comic.vip',
];

/// Breeze 禁漫插件同款直连：不走网页镜像，走 API 域名池竞速，
/// 哪个先回用哪个（网页镜像在部分网络会跳 vip 超时）。
const _jmApiBases = [
  'https://www.cdnutc.cc',
  'https://www.cdngwc.net',
  'https://www.cdngwc.club',
  'https://www.cdnutc.me',
];
const _jmImageBase = 'https://cdn-msp3.jmdanjonproxy.vip';
String? _jmPreferredBase;

Future<T> _raceFirst<T>(List<Future<T> Function()> tasks) async {
  final completer = Completer<T>();
  var remaining = tasks.length;
  Object? last;
  for (final task in tasks) {
    unawaited(() async {
      try {
        final v = await task();
        if (!completer.isCompleted) completer.complete(v);
      } catch (e) {
        last = e;
        if (--remaining == 0 && !completer.isCompleted) {
          completer.completeError(last ?? StateError('load failed'));
        }
      }
    }());
  }
  return completer.future;
}

/// 网页镜像竞速：三镜像同时请求，先成功先用，不再串行等超时。
Future<String> _fetchMangaHtml(String path, {String? cookie}) => _raceFirst([
  for (final base in _mangaMirrors)
    () => _fetchHtml('$base$path', cookie: cookie),
]);

const _jmUa =
    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36';

Future<Map<String, dynamic>> _jmApiGet(
  String path,
  Map<String, String> params, {
  String? cookie,
}) async {
  // 已知能通的域名先单独走它（不再每请求四路竞速抢带宽，
  // 这是漫画加载慢的主因）；失败才竞速其余域名。
  Future<Map<String, dynamic>> attempt(String base) async {
    final ts = '${DateTime.now().millisecondsSinceEpoch ~/ 1000}';
    final token = md5.convert(utf8.encode('${ts}185Hcomic3PAPP7R')).toString();
    final uri = Uri.parse('$base$path').replace(queryParameters: params);
    final req = await _mangaClient.getUrl(uri);
    req.headers.set('Token', token);
    req.headers.set('Tokenparam', '$ts,2.1.14');
    req.headers.set(HttpHeaders.userAgentHeader, _jmUa);
    if (cookie != null && cookie.isNotEmpty) {
      req.headers.set(HttpHeaders.cookieHeader, cookie);
    }
    final resp = await req.close().timeout(const Duration(seconds: 6));
    final body = await resp
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 15));
    final decoded = jsonDecode(body) as Map<String, dynamic>;
    if (resp.statusCode != 200 || decoded['code'] != 200) {
      throw StateError('${decoded['errorMsg'] ?? 'HTTP ${resp.statusCode}'}');
    }
    final data = decoded['data'];
    Map<String, dynamic> out;
    if (data is Map<String, dynamic>) {
      out = data;
    } else if (data is List) {
      out = {'list': data};
    } else if (data is String && data.isNotEmpty) {
      final plain = await const MethodChannel(
        'duanju/device',
      ).invokeMethod<String>('aesEcbDecrypt', {'data': data, 'key': token});
      final v = jsonDecode(plain!);
      out = v is Map<String, dynamic> ? v : {'list': v};
    } else {
      throw StateError('empty api data');
    }
    _jmPreferredBase = base;
    return out;
  }

  final preferred = _jmPreferredBase;
  if (preferred != null) {
    try {
      return await attempt(preferred).timeout(const Duration(seconds: 8));
    } catch (_) {
      _jmPreferredBase = null;
    }
  }
  return _raceFirst([
    for (final base in _jmApiBases.where((b) => b != preferred))
      () => attempt(base),
  ]);
}

/// Breeze 插件同款 API 登录：POST /login 走 API 域名池竞速，
/// 不连 18comic.vip 等网页镜像（部分网络超时）。返回登录 Cookie(AVS)。
Future<String> _jmApiLogin(String user, String pass) {
  final bases = [
    ?_jmPreferredBase,
    ..._jmApiBases.where((b) => b != _jmPreferredBase),
  ];
  return _raceFirst([
    for (final base in bases)
      () async {
        final ts = '${DateTime.now().millisecondsSinceEpoch ~/ 1000}';
        final token = md5
            .convert(utf8.encode('${ts}185Hcomic3PAPP7R'))
            .toString();
        final req = await _mangaClient.postUrl(Uri.parse('$base/login'));
        req.headers.set('Token', token);
        req.headers.set('Tokenparam', '$ts,2.1.14');
        req.headers.set(HttpHeaders.userAgentHeader, _jmUa);
        req.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/x-www-form-urlencoded',
        );
        req.write(
          'username=${Uri.encodeQueryComponent(user)}'
          '&password=${Uri.encodeQueryComponent(pass)}',
        );
        final resp = await req.close().timeout(const Duration(seconds: 15));
        final cookies = <String>[];
        for (final c in resp.headers['set-cookie'] ?? const <String>[]) {
          final pair = c.split(';').first.trim();
          if (pair.contains('=')) cookies.add(pair);
        }
        final body = await resp
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 15));
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (resp.statusCode != 200 || decoded['code'] != 200) {
          throw StateError('${decoded['errorMsg'] ?? '登录失败，账号或密码不对'}');
        }
        if (cookies.isEmpty) throw StateError('登录失败，未拿到登录状态');
        _jmPreferredBase = base;
        return cookies.join('; ');
      },
  ]);
}

/// 取消云收藏：POST /favorite 是 Toggle 接口（aid），不竞速、不重试，
/// 防超时重发把状态二次翻转。期望返回 type=remove；若实际是 add
/// （原本没收藏被误加），立刻再请求一次回滚还原。
Future<void> _jmApiRemoveFavorite(String cookie, String albumId) async {
  final base = _jmPreferredBase ?? _jmApiBases.first;
  Future<Map<String, dynamic>> post() async {
    final ts = '${DateTime.now().millisecondsSinceEpoch ~/ 1000}';
    final token = md5.convert(utf8.encode('${ts}185Hcomic3PAPP7R')).toString();
    final req = await _mangaClient.postUrl(Uri.parse('$base/favorite'));
    req.headers.set('Token', token);
    req.headers.set('Tokenparam', '$ts,2.1.14');
    req.headers.set(HttpHeaders.userAgentHeader, _jmUa);
    req.headers.set(HttpHeaders.cookieHeader, cookie);
    req.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/x-www-form-urlencoded',
    );
    req.write('aid=${Uri.encodeQueryComponent(albumId)}');
    final resp = await req.close().timeout(const Duration(seconds: 15));
    final body = await resp
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 15));
    final decoded = jsonDecode(body) as Map<String, dynamic>;
    if (resp.statusCode != 200 || decoded['code'] != 200) {
      throw StateError('${decoded['errorMsg'] ?? '取消收藏失败'}');
    }
    final data = decoded['data'];
    if (data is Map<String, dynamic>) return data;
    if (data is String && data.isNotEmpty) {
      final plain = await const MethodChannel(
        'duanju/device',
      ).invokeMethod<String>('aesEcbDecrypt', {'data': data, 'key': token});
      final v = jsonDecode(plain!);
      if (v is Map<String, dynamic>) return v;
    }
    throw StateError('取消收藏失败，接口无返回');
  }

  final data = await post();
  if (data['type'] == 'remove') return;
  if (data['type'] == 'add') {
    await post(); // 回滚误加，还原未收藏状态
    throw StateError('这本原本不在云收藏里');
  }
  throw StateError('${data['msg'] ?? '取消收藏失败'}');
}

// 漫画列表统一按时间最新到旧排序（o=mr）；排行榜按热度（o=mp）。
const _mangaCats = <(String, String)>[
  ('推荐', '/promote?o=mr'),
  ('最新', '/albums?o=mr'),
  ('排行榜', '/albums?o=mp'),
  ('每周必看', '/week-latest?o=mr'),
  ('同人', '/albums/doujin?o=mr'),
  ('单本', '/albums/single?o=mr'),
  ('短篇', '/albums/short?o=mr'),
  ('韩漫', '/albums/hanman?o=mr'),
  ('美漫', '/albums/meiman?o=mr'),
];

/// 推荐页分组（标题, 路径），横滑封面排版，与参考图一致。
/// {week} 按当天星期替换，如周四连载更新。
const _mangaGroups = <(String, String)>[
  ('{week}连载更新', '/serialization?date={weekday}&o=mr'),
  ('C108&推荐本本', '/promote-section?id=29&o=mr'),
  ('禁漫去码&全彩化', '/promote-section?id=30&o=mr'),
  ('禁漫汉化组', '/promote-section?id=998&o=mr'),
  ('韩漫更新', '/albums/hanman?o=mr'),
  ('其他更新', '/promote-section?id=1000&o=mr'),
];

String _mangaGroupTitle(String title) {
  if (!title.contains('{week}')) return title;
  const weeks = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
  return title.replaceAll('{week}', weeks[DateTime.now().weekday - 1]);
}

List<_Comic> _parseAlbums(String html) {
  final out = <_Comic>[];
  final seen = <String>{};
  // 列表页 img 直接 src；搜索页是懒加载 src=blank + data-original，两种都要认。
  final re = RegExp(
    r'href="/album/(\d+)[^"]*">\s*<img[^>]*?title="([^"]*)"[^>]*?>',
  );
  final srcRe = RegExp(r'\bsrc="([^"]+)"');
  final lazyRe = RegExp(r'data-(?:original|src)="([^"]+)"');
  for (final m in re.allMatches(html)) {
    final id = m.group(1)!;
    final tag = m.group(0)!;
    var cover =
        lazyRe.firstMatch(tag)?.group(1) ?? srcRe.firstMatch(tag)?.group(1);
    // 懒加载占位图/没解析到封面时，按 id 拼备用封面，不丢这本漫画。
    if (cover == null || cover.contains('blank.jpg')) {
      cover = _fallbackCovers(id).first;
    } else {
      cover = _normalizeCoverUrl(cover);
    }
    if (!seen.add(id) || !seen.add(cover)) continue;
    out.add(_Comic(id, _unescape(m.group(2)!), cover));
  }
  return out;
}

// ---- 漫画封面磁盘缓存：下载一次存本地，后台退出/重启重进直接读盘秒开 ----
Directory? _coverCacheDirCache;
final _coverDiskIndex = <String>{};
final _coverBytesCache = <String, Uint8List>{};
final _coverInFlight = <String, Future<Uint8List?>>{};
final _coverWarmQueue = <String>[];
final _coverWarmQueued = <String>{};
int _coverWarmRunning = 0;

Future<Directory> _coverCacheDir() async {
  final cached = _coverCacheDirCache;
  if (cached != null) return cached;
  // 持久目录（support）而非系统缓存目录：缓存目录会被系统/清理
  // 工具整目录清掉，退出重进封面就全要重下（用户反馈真因之一）。
  final base = await getApplicationSupportDirectory();
  final dir = Directory('${base.path}/covers/manga_covers');
  if (!await dir.exists()) await dir.create(recursive: true);
  _coverCacheDirCache = dir;
  _indexCoverDir(dir, _coverDiskIndex);
  return dir;
}

void _indexCoverDir(Directory dir, Set<String> index) {
  try {
    for (final e in dir.listSync()) {
      if (e is File) index.add(e.path.split('/').last);
    }
  } catch (_) {}
}

/// 启动时（首帧前）把漫画+动漫封面磁盘目录解析好并建索引，
/// 并把旧缓存目录的封面迁到持久目录；之后封面组件同步命中
/// 磁盘文件直接出图，不再先闪占位再异步读盘像重新加载。
Future<void> initSectionCoverCache() async {
  try {
    final manga = await _coverCacheDir();
    final anime = await _animeCoverDir();
    final legacyBase = await getApplicationCacheDirectory();
    for (final (name, dir, index) in [
      ('manga_covers', manga, _coverDiskIndex),
      ('anime_covers', anime, _animeCoverDiskIndex),
    ]) {
      final legacy = Directory('${legacyBase.path}/$name');
      if (!await legacy.exists()) continue;
      for (final e in legacy.listSync()) {
        if (e is! File) continue;
        final fileName = e.path.split('/').last;
        if (index.contains(fileName)) continue;
        try {
          await e.copy('${dir.path}/$fileName');
          index.add(fileName);
        } catch (_) {}
      }
    }
  } catch (_) {}
}

File? _mangaCoverFileSync(String rawUrl) {
  final dir = _coverCacheDirCache;
  if (dir == null) return null;
  // 新键（去查询串）优先，旧键文件兜底，已下载封面不重下。
  for (final key in [_mangaCoverKey(rawUrl), _normalizeCoverUrl(rawUrl)]) {
    final name = '${md5.convert(utf8.encode(key))}.img';
    if (!_coverDiskIndex.contains(name)) continue;
    final file = File('${dir.path}/$name');
    if (file.existsSync()) return file;
  }
  return null;
}

/// 封面镜像竞速：候选域名并行请求，先拿到真图片先用。
Future<(Uint8List, String?)?> _raceMangaCover(
  String url,
  HttpClient client,
) async {
  final all = _mangaCoverCandidates(url);
  // 分波竞速：先已学/原域名等前 4 个，全失败再试其余，
  // 避免每张卡 9 路并行抢带宽拖卡滚动。
  for (var wave = 0; wave < all.length; wave += 4) {
    final candidates = all.skip(wave).take(4).toList();
    final got = await _raceMangaCoverWave(candidates, client);
    if (got != null) return got;
  }
  return null;
}

Future<(Uint8List, String?)?> _raceMangaCoverWave(
  List<String> candidates,
  HttpClient client,
) async {
  final completer = Completer<(Uint8List, String?)?>();
  var remaining = candidates.length;
  for (final candidate in candidates) {
    unawaited(() async {
      try {
        final req = await client.getUrl(Uri.parse(candidate));
        req.headers.set(HttpHeaders.refererHeader, 'https://18comic.ink/');
        req.headers.set(HttpHeaders.acceptHeader, 'image/*');
        req.headers.set(HttpHeaders.acceptLanguageHeader, 'zh-CN,zh;q=0.9');
        req.headers.set(HttpHeaders.userAgentHeader, _jmUa);
        final resp = await req.close().timeout(const Duration(seconds: 6));
        if (resp.statusCode != 200) {
          await resp.drain<void>().catchError((_) {});
          throw StateError('HTTP ${resp.statusCode}');
        }
        final bytes = await resp
            .fold<BytesBuilder>(BytesBuilder(), (b, chunk) => b..add(chunk))
            .then((b) => b.takeBytes())
            .timeout(const Duration(seconds: 6));
        if (!_looksLikeImage(bytes)) throw StateError('not image');
        if (!completer.isCompleted) {
          completer.complete((bytes, Uri.tryParse(candidate)?.host));
        }
      } catch (_) {
        if (--remaining == 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }
    }());
  }
  if (candidates.isEmpty) return null;
  return completer.future;
}

/// 阅读图下载：单路顺序换镜像（已学域名优先），不用封面的
/// 4 路竞速——阅读页图大，4 路并行抢带宽且封面竞速给正文
/// 只有 6 秒总超时，慢网大图下到一半被杀，就是「有些页能
/// 加载、有些一直转圈」。这里改空闲超时：只要还在来数据就
/// 不断，10 秒没新数据才判死换下一个镜像。
Future<(Uint8List, String?)?> _downloadReaderBytes(
  String url,
  HttpClient client,
) async {
  for (final candidate in _mangaCoverCandidates(url).take(6)) {
    try {
      final req = await client
          .getUrl(Uri.parse(candidate))
          .timeout(const Duration(seconds: 8));
      req.headers.set(HttpHeaders.refererHeader, 'https://18comic.ink/');
      req.headers.set(HttpHeaders.acceptHeader, 'image/*');
      req.headers.set(HttpHeaders.acceptLanguageHeader, 'zh-CN,zh;q=0.9');
      req.headers.set(HttpHeaders.userAgentHeader, _jmUa);
      final resp = await req.close().timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) {
        await resp.drain<void>().catchError((_) {});
        continue;
      }
      final builder = BytesBuilder();
      final started = DateTime.now();
      await for (final chunk in resp.timeout(const Duration(seconds: 10))) {
        builder.add(chunk);
        if (DateTime.now().difference(started) >
            const Duration(seconds: 90)) {
          throw TimeoutException('reader image too slow');
        }
      }
      final bytes = builder.takeBytes();
      if (!_looksLikeImage(bytes)) continue;
      return (bytes, Uri.tryParse(candidate)?.host);
    } catch (_) {
      // 换下一个镜像继续。
    }
  }
  return null;
}

Future<Uint8List?> _loadCoverBytes(
  String rawUrl, {
  bool remember = true,
  bool reader = false,
}) {
  final url = _normalizeCoverUrl(rawUrl);
  final key = _mangaCoverKey(rawUrl);
  final hit = _coverBytesCache[key] ?? _coverBytesCache[url];
  if (hit != null) return Future.value(hit);
  final flying = _coverInFlight[key];
  if (flying != null) return flying;
  final future = () async {
    try {
      final dir = await _coverCacheDir();
      final file = File('${dir.path}/${md5.convert(utf8.encode(key))}.img');
      final legacy = File('${dir.path}/${md5.convert(utf8.encode(url))}.img');
      final onDisk = await file.exists() ? file : legacy;
      if (await onDisk.exists() && await onDisk.length() > 0) {
        final bytes = await onDisk.readAsBytes();
        if (_looksLikeImage(bytes)) {
          _coverDiskIndex.add(onDisk.path.split('/').last);
          if (remember) _rememberCover(key, bytes);
          return bytes;
        }
        // 旧版把验证页 HTML 当图片存进了磁盘缓存，删掉重新下。
        unawaited(onDisk.delete().catchError((_) => onDisk));
      }
      // 封面竞速：镜像域名并行试、哪个先回用哪个（此前串行
      // 逐个试，一个死域名等 8 秒、8 个最长拖 64 秒，整页
      // 封面看着全不加载）。带与列表接口一致的 UA/语言头。
      final got = reader
          ? await _downloadReaderBytes(url, _mangaClient)
          : await _raceMangaCover(url, _mangaClient);
      if (got != null) {
        final (bytes, host) = got;
        if (host != null && _mangaCoverHosts.contains(host)) {
          _learnedMangaCoverHost = host;
        }
        if (remember) _rememberCover(key, bytes);
        try {
          await file.writeAsBytes(bytes, flush: true);
          _coverDiskIndex.add(file.path.split('/').last);
        } catch (_) {}
        return bytes;
      }
      // 直连全失败且订阅代理在跑时，只封面走节点代理兜底
      // （不改其他流量分流规则）。
      final vpn = VpnController.instance;
      if (vpn.running && vpn.port > 0 && vpn.mode != 'direct') {
        final proxyClient = HttpClient()
          ..connectionTimeout = const Duration(seconds: 8)
          ..userAgent = _ua
          ..findProxy = (_) => 'PROXY 127.0.0.1:${vpn.port}';
        try {
          final viaProxy = reader
              ? await _downloadReaderBytes(url, proxyClient)
              : await _raceMangaCover(url, proxyClient);
          if (viaProxy != null) {
            final (bytes, _) = viaProxy;
            if (remember) _rememberCover(key, bytes);
            try {
              await file.writeAsBytes(bytes, flush: true);
              _coverDiskIndex.add(file.path.split('/').last);
            } catch (_) {}
            return bytes;
          }
        } finally {
          proxyClient.close(force: true);
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }();
  _coverInFlight[key] = future;
  unawaited(future.whenComplete(() => _coverInFlight.remove(key)));
  return future;
}

void _rememberCover(String url, Uint8List bytes) {
  _coverBytesCache[url] = bytes;
  // 内存里最多留 160 张防卡死，磁盘缓存不受影响。
  while (_coverBytesCache.length > 400) {
    _coverBytesCache.remove(_coverBytesCache.keys.first);
  }
}

/// 后台预热封面到磁盘缓存（限并发，不抢前台带宽）。
void _warmMangaCovers(Iterable<String> urls) {
  for (final raw in urls) {
    final u = _normalizeCoverUrl(raw);
    // 队列封顶 600（此前 80，启动预加载三区几百张大半被直接
    // 丢弃、根本没预加载到）；限并发防抢滑动带宽。
    if (_coverWarmQueue.length >= 600) break;
    if (_coverBytesCache.containsKey(_mangaCoverKey(u)) ||
        _coverDiskIndex.contains(
          '${md5.convert(utf8.encode(_mangaCoverKey(u)))}.img',
        ) ||
        _coverDiskIndex.contains('${md5.convert(utf8.encode(u))}.img') ||
        _coverInFlight.containsKey(_mangaCoverKey(u)) ||
        !_coverWarmQueued.add(_mangaCoverKey(u))) {
      continue;
    }
    _coverWarmQueue.add(u);
  }
  // 滚动中不开新预热（已在跑的不打断），停下自动续泵：
  // 带宽先给正滑到的可见封面。
  if (ScrollPauseGate.isScrolling) {
    ScrollPauseGate.runWhenIdle(
      _warmMangaCovers,
      () => _warmMangaCovers(const []),
    );
    return;
  }
  while (_coverWarmRunning < 2 && _coverWarmQueue.isNotEmpty) {
    final u = _coverWarmQueue.removeAt(0);
    _coverWarmQueued.remove(_mangaCoverKey(u));
    _coverWarmRunning++;
    unawaited(
      _loadCoverBytes(u).whenComplete(() {
        _coverWarmRunning--;
        _warmMangaCovers(const []);
      }),
    );
  }
}

/// 封面强制重试信号：下拉刷新时 bump，失败占位的封面清掉
/// 失败标记立刻重新请求（此前刷新只拉列表、封面不重试）。
final _mangaCoverRetryEpoch = ValueNotifier<int>(0);

/// 漫画封面：先内存/磁盘缓存秒开，没有才下载并存盘；加载中是灰底占位不空白。
class _MangaCover extends StatefulWidget {
  const _MangaCover(
    this.url, {
    this.width,
    this.comicId,
    this.backdrop = false,
    this.contain = false,
  });
  final String url;
  final String? comicId;
  // 背景模糊层用：占位完全透明、无图标，透出自定义背景不闪色。
  final bool backdrop;
  final bool contain;
  final double? width;
  @override
  State<_MangaCover> createState() => _MangaCoverState();
}

class _MangaCoverState extends State<_MangaCover> {
  Uint8List? _bytes;
  File? _file;
  Timer? _retryTimer;
  int _retries = 0;
  @override
  void initState() {
    super.initState();
    _mangaCoverRetryEpoch.addListener(_forceRetry);
    _bytes = _coverBytesCache[_mangaCoverKey(widget.url)];
    // 磁盘命中同步出图：重启重进不闪占位、不像重新加载。
    _file = _bytes == null ? _mangaCoverFileSync(widget.url) : null;
    if (_bytes == null && _file == null) _fetch();
  }

  void _forceRetry() {
    if (!mounted || _bytes != null || _file != null) return;
    _retries = 0;
    _retryTimer?.cancel();
    _fetch();
  }

  @override
  void didUpdateWidget(_MangaCover old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) {
      _bytes = _coverBytesCache[_mangaCoverKey(widget.url)];
      _file = _bytes == null ? _mangaCoverFileSync(widget.url) : null;
      if (_bytes == null && _file == null) _fetch();
    }
  }

  @override
  void dispose() {
    _mangaCoverRetryEpoch.removeListener(_forceRetry);
    _retryTimer?.cancel();
    super.dispose();
  }

  void _fetch() {
    final url = widget.url;
    unawaited(() async {
      // 原地址失败就依次试按 id 拼的备用封面，不再永久空白书图标。
      final candidates = <String>{
        url,
        if (widget.comicId != null) ..._fallbackCovers(widget.comicId!),
      };
      for (final candidate in candidates) {
        final bytes = await _loadCoverBytes(candidate);
        if (!mounted || widget.url != url) return;
        if (bytes != null) {
          setState(() => _bytes = bytes);
          return;
        }
      }
      // 失败自动退避重试（此前失败一次永久占位，下载漫画后
      // 首屏封面全灭就是这个）。滚回来重建也会再试。
      if (!mounted || widget.url != url || _retries >= 6) return;
      _retries++;
      _retryTimer?.cancel();
      _retryTimer = Timer(
        Duration(seconds: [2, 4, 8, 15, 25, 40][_retries - 1]),
        () {
          if (mounted && _bytes == null && _file == null) _fetch();
        },
      );
    }());
  }

  @override
  Widget build(BuildContext context) {
    // 必须把框的宽高明确给图片：只写 contain 不定尺寸时图片按原宽撑满、
    // 上下超出框被裁掉（封面变方框横图就是这个原因）。
    return LayoutBuilder(
      builder: (context, constraints) => _buildSized(
        context,
        widget.width ??
            (constraints.hasBoundedWidth ? constraints.maxWidth : null),
        constraints.hasBoundedHeight ? constraints.maxHeight : null,
      ),
    );
  }

  Widget _buildSized(BuildContext context, double? width, double? height) {
    final bytes = _bytes;
    if (bytes == null && _file == null) {
      return ColoredBox(
        color: widget.backdrop
            ? Colors.transparent
            : Theme.of(context).colorScheme.surfaceContainerHighest,
        child: SizedBox(
          width: width,
          height: height ?? (width == null ? null : width * 4 / 3),
          child: widget.backdrop
              ? null
              : const Center(child: Icon(Icons.menu_book_rounded)),
        ),
      );
    }
    final image = bytes == null
        ? Image.file(
            _file!,
            width: width,
            height: height,
            fit: widget.contain ? BoxFit.contain : BoxFit.cover,
            cacheWidth: 260,
            filterQuality: FilterQuality.low,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          )
        : Image.memory(
            bytes,
            width: width,
            height: height,
            // 封面完整显示不裁切放大；只有背景模糊层才铺满裁切。
            fit: widget.contain ? BoxFit.contain : BoxFit.cover,
            cacheWidth: 260,
            filterQuality: FilterQuality.low,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => ColoredBox(
              color: widget.backdrop
                  ? Colors.transparent
                  : Theme.of(context).colorScheme.surfaceContainerHighest,
              child: SizedBox(
                width: width,
                height: height,
                child: widget.backdrop
                    ? null
                    : const Center(child: Icon(Icons.menu_book_rounded)),
              ),
            ),
          );
    if (!widget.backdrop) {
      // 封面本身 3:4 填满框，不垫白色底，绝不出现白边。
      return image;
    }
    // 背景层从页面底色淡入封面色，不突然跳色闪一下。
    return TweenAnimationBuilder<double>(
      key: ValueKey('backdrop-${widget.url}'),
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
      builder: (_, value, child) => Opacity(opacity: value, child: child),
      child: image,
    );
  }
}

// ---- 漫画数据缓存：启动预加载 + 持久化，点进秒开、切走回来不重载 ----
typedef _MangaGroups = List<(String, List<_Comic>)>;
_MangaGroups _mangaCachedGroups = [];
final _mangaCatCache = <String, List<_Comic>>{};
Future<void>? _mangaPreloadFuture;
// 6 个推荐分区点进去的分区页预加载缓存：启动就预拉每区前两页+封面，
// 点「看全部」直接显示不转圈，滚动时下一页已提前预取好。
final _mangaGroupPageCache = <String, List<_Comic>>{};
final _mangaGroupPageLoaded = <String, int>{};

void _persistGroupPages(LocalStore store) {
  unawaited(
    store.preferences.setString(
      'manga_group_pages_cache_v2',
      jsonEncode({
        for (final e in _mangaGroupPageCache.entries)
          e.key: {
            // 只存前 72 本；存的页数与条数对齐，重开接着往后拉不跳页。
            'page': e.value.length > 72
                ? 2
                : (_mangaGroupPageLoaded[e.key] ?? 1),
            'items': [for (final c in e.value.take(72)) c.toJson()],
          },
      }),
    ),
  );
}

void _restoreGroupPages(LocalStore store) {
  if (_mangaGroupPageCache.isNotEmpty) return;
  try {
    final raw = store.preferences.getString('manga_group_pages_cache_v2');
    if (raw == null || raw.isEmpty) return;
    (jsonDecode(raw) as Map<String, dynamic>).forEach((k, v) {
      final m = v as Map<String, dynamic>;
      _mangaGroupPageCache[k] = [
        for (final c in m['items'] as List)
          _Comic.fromJson(c as Map<String, dynamic>),
      ];
      _mangaGroupPageLoaded[k] = (m['page'] as num?)?.toInt() ?? 1;
    });
  } catch (_) {}
}

final _mangaGroupsVersion = ValueNotifier<int>(0);

/// 把新到分组合并进缓存（按标题替换），没到的旧分组保留，不丢分组。
void _mergeMangaGroup(String title, List<_Comic> items) {
  final map = {for (final g in _mangaCachedGroups) g.$1: g.$2};
  map[title] = items;
  // 推荐页分组之间去重：同一本/同一封面只在第一个分组出现，不重复刷屏。
  final seenIds = <String>{};
  final seenCovers = <String>{};
  for (final g in _mangaGroups) {
    final t = _mangaGroupTitle(g.$1);
    final list = map[t];
    if (list == null) continue;
    // 「最新更新」排最后且与前面分组同为最新排序，去重会把它滤空，
    // 故不参与跨分组去重，照常显示最新 12 本。
    if (t == '其他更新' || t == '韩漫更新') continue;
    map[t] = [
      for (final c in list)
        if (seenIds.add(c.id) && seenCovers.add(c.cover)) c,
    ];
  }
  _mangaCachedGroups = [
    for (final g in _mangaGroups)
      if (map[_mangaGroupTitle(g.$1)] != null)
        (_mangaGroupTitle(g.$1), map[_mangaGroupTitle(g.$1)]!),
  ];
  _mangaGroupsVersion.value++;
}

String _encodeGroups(_MangaGroups groups) => jsonEncode([
  for (final g in groups)
    {
      't': g.$1,
      'items': [for (final c in g.$2) c.toJson()],
    },
]);
_MangaGroups _decodeGroups(String? raw) {
  if (raw == null || raw.isEmpty) return [];
  try {
    return [
      for (final g in jsonDecode(raw) as List)
        (
          (g as Map<String, dynamic>)['t'] as String,
          [
            for (final c in g['items'] as List)
              _Comic.fromJson(c as Map<String, dynamic>),
          ],
        ),
    ];
  } catch (_) {
    return [];
  }
}

/// Breeze 同款：搜索/分类/分组列表走 API 域名池，不走网页镜像
/// （镜像被 Cloudflare 403 时搜索直接不加载）。网页路径映射到 API：
/// 搜索 -> /search，分类 -> /categories/filter，最新 -> /latest，
/// 排行榜(o=mp) -> /categories/filter?c=0&o=mp。
Future<List<_Comic>> _fetchMangaPathApi(String path) async {
  final uri = Uri.parse(path);
  final q = uri.queryParameters;
  final page = q['page'] ?? '1';
  final order = q['o'] ?? 'mr';
  final Map<String, dynamic> d;
  if (uri.path.startsWith('/promote')) {
    // 推荐/分组板块走 JM /promote：每板块独立 content，不串。
    // /promote-section?id=N 只取该板块；/promote 合并全部板块。
    if (uri.path.startsWith('/promote-section') && page != '1') {
      return const [];
    }
    final promote = await _jmApiGet('/promote', {});
    final sections = promote['list'];
    final content = <dynamic>[];
    if (sections is List) {
      for (final section in sections) {
        if (section is! Map) continue;
        if (uri.path.startsWith('/promote-section') &&
            '${section['id']}' != (q['id'] ?? '')) {
          continue;
        }
        final items = section['content'];
        if (items is List) content.addAll(items);
      }
    }
    d = {'content': content};
  } else if (uri.path.startsWith('/serialization')) {
    // Breeze/JM 连载更新：date=星期(周一1..周日7)，与韩漫分类完全不同。
    d = await _jmApiGet('/serialization', {
      'date': q['date'] ?? '${DateTime.now().weekday}',
      'page': page,
    });
  } else if (uri.path.startsWith('/week-latest')) {
    // 每周必看：先取最新一期 id，再拉该期列表，不再误用韩漫。
    final weeks = await _jmApiGet('/week', {});
    final cats = weeks['categories'];
    final id = cats is List && cats.isNotEmpty && cats.first is Map
        ? '${(cats.first as Map)['id'] ?? ''}'
        : '';
    if (id.isEmpty) throw StateError('empty');
    d = await _jmApiGet('/week/filter', {'id': id, 'page': page});
  } else if (uri.path.startsWith('/search')) {
    d = await _jmApiGet('/search', {
      'search_query': q['search_query'] ?? '',
      'page': page,
      'o': order,
      't': 'a',
    });
  } else if (uri.path.startsWith('/albums/')) {
    d = await _jmApiGet('/categories/filter', {
      'c': uri.pathSegments.last,
      'o': order,
      'page': page,
    });
  } else if (order == 'mp') {
    d = await _jmApiGet('/categories/filter', {
      'c': '0',
      'o': 'mp',
      'page': page,
    });
  } else {
    d = await _jmApiGet('/latest', {'page': page});
  }
  final raw = d['content'] ?? d['list'] ?? d['albums'] ?? const [];
  final rows = <(int, _Comic)>[];
  final seen = <String>{};
  if (raw is List) {
    for (final e in raw) {
      if (e is! Map) continue;
      final id = '${e['id'] ?? e['aid'] ?? ''}';
      if (id.isEmpty || id == 'null' || !seen.add(id)) continue;
      final img = '${e['image'] ?? e['cover'] ?? ''}';
      final updated =
          int.tryParse('${e['update_at'] ?? e['updated_at'] ?? 0}') ?? 0;
      rows.add((
        updated,
        _Comic(
          id,
          '${e['name'] ?? e['title'] ?? ''}',
          img.startsWith('http')
              ? _normalizeCoverUrl(img)
              : _fallbackCovers(id).first,
        ),
      ));
    }
  }
  if (rows.isEmpty) {
    if (page != '1') return const [];
    throw StateError('empty');
  }
  // 漫画顺序从最新往旧：有更新时间的按 update_at 倒序（排行榜 o=mp 除外，
  // 保持源站热度序）；无时间的保持源站 o=mr 原序。
  if (order != 'mp' && rows.any((r) => r.$1 > 0)) {
    rows.sort((a, b) => b.$1.compareTo(a.$1));
  }
  return [for (final r in rows) r.$2];
}

Future<List<_Comic>> _fetchMangaPath(String rawPath) async {
  final path = rawPath.replaceAll('{weekday}', '${DateTime.now().weekday}');
  try {
    return await _fetchMangaPathApi(path).timeout(const Duration(seconds: 25));
  } catch (_) {
    // API 池全挂才退回网页镜像竞速。
    final html = await _fetchMangaHtml(
      path,
    ).timeout(const Duration(seconds: 25));
    final items = _parseAlbums(html);
    if (items.isEmpty) throw StateError('empty');
    return items;
  }
}

// ---- 云收藏预加载：启动预拉收藏列表+封面，点进云收藏秒开 ----
List<_Comic> _cloudCachedItems = [];
Future<void>? _cloudPreloadFuture;

List<_Comic> _decodeComics(String? raw) {
  if (raw == null || raw.isEmpty) return [];
  try {
    return [
      for (final c in jsonDecode(raw) as List)
        _Comic.fromJson(c as Map<String, dynamic>),
    ];
  } catch (_) {
    return [];
  }
}

Future<List<_Comic>> _fetchCloudFavoritesApi(String cookie) async {
  final all = <_Comic>[];
  final seen = <String>{};
  for (var page = 1; page <= 20; page++) {
    final d = await _jmApiGet('/favorite', {
      'folder_id': '0',
      'page': '$page',
      'o': 'mr',
    }, cookie: cookie);
    final raw = d['list'] ?? d['albums'] ?? d['data'] ?? const [];
    if (raw is! List || raw.isEmpty) break;
    var added = 0;
    for (final e in raw) {
      if (e is! Map) continue;
      final id = '${e['id'] ?? e['aid'] ?? ''}';
      if (id.isEmpty || id == 'null' || !seen.add(id)) continue;
      final title = '${e['name'] ?? e['title'] ?? ''}';
      final img = '${e['image'] ?? e['cover'] ?? ''}';
      all.add(
        _Comic(
          id,
          title,
          img.startsWith('http')
              ? _normalizeCoverUrl(img)
              : _fallbackCovers(id).first,
        ),
      );
      added++;
    }
    if (added == 0) break;
  }
  return all;
}

/// 启动预拉云收藏：先用持久缓存封面预热，再后台拉最新列表存缓存+预热封面。
/// 未登录直接跳过；失败不报错、不清旧缓存（点进云收藏还能秒开旧内容）。
Future<void> _preloadCloudFavorites(LocalStore store) {
  if (_cloudCachedItems.isEmpty) {
    _cloudCachedItems = _decodeComics(
      store.preferences.getString('manga_cloud_cache'),
    );
  }
  // 云收藏封面优先预热（队列封顶+限并发在 _warmMangaCovers 里，不卡死）。
  _warmMangaCovers(_cloudCachedItems.take(60).map((c) => c.cover));
  final cookie = store.preferences.getString('manga_cloud_cookie');
  if (cookie == null || cookie.isEmpty) return Future.value();
  return _cloudPreloadFuture ??= () async {
    try {
      final items = await _fetchCloudFavoritesApi(cookie);
      if (items.isNotEmpty) {
        _cloudCachedItems = items;
        await store.preferences.setString(
          'manga_cloud_cache',
          jsonEncode(items.map((e) => e.toJson()).toList()),
        );
        _warmMangaCovers(items.take(60).map((c) => c.cover));
      }
    } catch (_) {
    } finally {
      _cloudPreloadFuture = null;
    }
  }();
}

/// 启动时后台预加载：先读持久缓存（秒开），再后台刷新并预下封面。
/// [context] 可选，用于 precacheImage 把封面解码进图片缓存。
Future<void> preloadMangaSection(LocalStore store, [BuildContext? context]) {
  if (_mangaCachedGroups.isEmpty) {
    _mangaCachedGroups = _decodeGroups(
      store.preferences.getString('manga_groups_cache_v4'),
    );
    // 分类缓存一并恢复，切分类也不用等。
    try {
      final raw = store.preferences.getString('manga_cats_cache_v4');
      if (raw != null && raw.isNotEmpty) {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        map.forEach((k, v) {
          _mangaCatCache[k] = [
            for (final c in v as List)
              _Comic.fromJson(c as Map<String, dynamic>),
          ];
        });
      }
    } catch (_) {}
  }
  // 6 分区页缓存恢复：点进任一分区直接显示上次预加载内容。
  _restoreGroupPages(store);
  _warmMangaCovers(
    _mangaGroupPageCache.values.expand((l) => l.take(36).map((c) => c.cover)),
  );
  // 云收藏启动预拉（列表+封面缓存），不等点进云收藏才加载。
  unawaited(_preloadCloudFavorites(store));
  // 封面预热进磁盘缓存：重启/后台重进也秒开。
  _warmMangaCovers(_mangaCachedGroups.expand((g) => g.$2.map((c) => c.cover)));
  _warmMangaCovers(
    _mangaCatCache.values.expand((l) => l.take(24).map((c) => c.cover)),
  );
  return _mangaPreloadFuture ??= () async {
    Future<void> persistCats() => store.preferences.setString(
      'manga_cats_cache_v4',
      jsonEncode({
        for (final e in _mangaCatCache.entries)
          e.key: [for (final c in e.value) c.toJson()],
      }),
    );
    // 同一路径只请求一次（最新=其他更新分组等共用；连载/韩漫路径已分开）。
    final byPath = <String, Future<List<_Comic>>>{};
    Future<List<_Comic>> fetchPath(String path) =>
        byPath.putIfAbsent(path, () => _fetchMangaPath(path));
    try {
      // 进软件就并行实时加载：推荐 6 分组 + 全部分类一起拉，不等分组完
      // 才拉分类；哪个先到先上屏/存缓存，点任何分类都不转圈。
      Future<bool> fetchGroup((String, String) g) async {
        try {
          final items = await fetchPath(g.$2);
          _mergeMangaGroup(_mangaGroupTitle(g.$1), items.take(12).toList());
          // 分区页预加载：整页存下（不只推荐排的 12 本），点进去秒开。
          final title = _mangaGroupTitle(g.$1);
          _mangaGroupPageCache[title] = items;
          _mangaGroupPageLoaded[title] = 1;
          _persistGroupPages(store);
          _warmMangaCovers(items.take(24).map((c) => c.cover));
          unawaited(
            store.preferences.setString(
              'manga_groups_cache_v4',
              _encodeGroups(_mangaCachedGroups),
            ),
          );
          return true;
        } catch (_) {
          return false;
        }
      }

      Future<bool> fetchCat(int i) async {
        final base = _mangaCats[i].$2;
        final path = base.contains('?') ? '$base&page=1' : '$base?page=1';
        try {
          final items = await fetchPath(path);
          if (items.isEmpty) return false;
          _mangaCatCache['cat$i'] = items;
          _warmMangaCovers(items.take(24).map((c) => c.cover));
          unawaited(persistCats());
          return true;
        } catch (_) {
          return false;
        }
      }

      // 6 分区第二页也预加载（每批 2 区，不抢带宽）：点进去往下滑
      // 第二页已经在本地，封面也提前下好。
      Future<void> fetchGroupPage2((String, String) g) async {
        final title = _mangaGroupTitle(g.$1);
        if ((_mangaGroupPageLoaded[title] ?? 0) >= 2) return;
        try {
          final sep = g.$2.contains('?') ? '&' : '?';
          final items = await fetchPath('${g.$2}${sep}page=2');
          final cur = _mangaGroupPageCache[title] ?? const <_Comic>[];
          final ids = cur.map((e) => e.id).toSet();
          _mangaGroupPageCache[title] = [
            ...cur,
            ...items.where((e) => !ids.contains(e.id)),
          ];
          _mangaGroupPageLoaded[title] = 2;
          _persistGroupPages(store);
          _warmMangaCovers(items.take(24).map((c) => c.cover));
        } catch (_) {}
      }

      final groupFutures = [for (final g in _mangaGroups) fetchGroup(g)];
      final groupResults = await Future.wait(groupFutures);
      for (var i = 0; i < _mangaGroups.length; i += 2) {
        await Future.wait([
          for (var j = i; j < i + 2 && j < _mangaGroups.length; j++)
            fetchGroupPage2(_mangaGroups[j]),
        ]);
      }
      // 分类分批拉（每批 3 个），不和分组一起十几路并发抢资源卡死。
      final catFutures = <Future<bool>>[];
      for (var i = 1; i < _mangaCats.length; i += 3) {
        final batch = [
          for (var j = i; j < i + 3 && j < _mangaCats.length; j++) fetchCat(j),
        ];
        catFutures.addAll(batch);
        await Future.wait(batch);
      }
      // 没加载上的分组立刻重试一轮（清掉失败的共用请求再拉）。
      final missing = [
        for (var i = 0; i < _mangaGroups.length; i++)
          if (!groupResults[i]) _mangaGroups[i],
      ];
      if (missing.isNotEmpty) {
        for (final g in missing) {
          byPath.remove(g.$2);
        }
        await Future.wait([for (final g in missing) fetchGroup(g)]);
        await Future.wait([for (final g in missing) fetchGroupPage2(g)]);
      }
      final catResults = await Future.wait(catFutures);
      final missingCats = [
        for (var i = 1; i < _mangaCats.length; i++)
          if (!catResults[i - 1]) i,
      ];
      if (missingCats.isNotEmpty) {
        for (final i in missingCats) {
          final base = _mangaCats[i].$2;
          byPath.remove(base.contains('?') ? '$base&page=1' : '$base?page=1');
        }
        await Future.wait([for (final i in missingCats) fetchCat(i)]);
      }
      if (_mangaCachedGroups.isNotEmpty) {
        await store.preferences.setString(
          'manga_groups_cache_v4',
          _encodeGroups(_mangaCachedGroups),
        );
      }
      await persistCats();
    } catch (_) {
    } finally {
      _mangaPreloadFuture = null;
    }
  }();
}

class _MangaSection extends StatefulWidget {
  const _MangaSection({
    required this.store,
    this.onBackExit,
    this.subTab = 0,
    this.onSubTabChanged,
  });
  final LocalStore store;
  final VoidCallback? onBackExit;
  final int subTab;
  final ValueChanged<int>? onSubTabChanged;
  @override
  State<_MangaSection> createState() => _MangaSectionState();
}

class _MangaSectionState extends State<_MangaSection> {
  int get _tab => widget.subTab; // 0 发现 1 云收藏 2 收藏本地（共用底栏控制）
  bool _searchOpen = false;
  List<(String, List<_Comic>)> _groups = [];
  int _cat = 0;
  int _page = 1;
  String _query = '';
  bool _loading = true;
  bool _loadingMore = false;
  String? _error;
  List<_Comic> _items = [];
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  // 云收藏：禁漫天堂账号登录后显示账号已收藏漫画。
  // 只存用户名和登录 Cookie，不存密码；Cookie 过期重新登录即可。
  String? _cloudUser;
  String? _cloudCookie;
  List<_Comic> _cloudItems = [];
  bool _cloudLoading = false;
  bool _cloudRefreshed = false; // 本次启动已后台刷新过云收藏
  // 云收藏文件夹（本地整理）：横排可拖动排序，排第一个的默认打开；
  // 漫画可长按拖进文件夹，也可点「选择」勾选多本添加。
  List<({String id, String name, List<String> comicIds})> _cloudFolders = [];
  String? _cloudFolderId; // null=全部
  String? _folderPulse; // 漫画落入/文件夹落位时弹性脉冲的文件夹 id（'all'=全部）
  bool _cloudSelecting = false;
  bool _cloudDeleting = false;
  final Set<String> _cloudSelectedIds = {};
  String? _cloudError;
  final _loginUser = TextEditingController();
  final _loginPass = TextEditingController();
  final _scroll = ScrollController();
  int _loadGen = 0; // 分类切换代次，旧请求结果不许串到新分类
  Map<String, _ReadProgress> _progress = {};

  /// 预加载封面进磁盘缓存，显示时直接读盘出图。
  void _preloadCovers(Iterable<_Comic> comics) {
    _warmMangaCovers(comics.map((c) => c.cover));
  }

  List<_Comic> get _shelf => _readList('manga_shelf');
  List<_Comic> get _history => _readList('manga_history');

  List<_Comic> _readList(String key) {
    final raw = widget.store.preferences.getString(key);
    if (raw == null || raw.isEmpty) return [];
    try {
      return (jsonDecode(raw) as List)
          .map((e) => _Comic.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> _writeList(String key, List<_Comic> list) => widget
      .store
      .preferences
      .setString(key, jsonEncode(list.map((e) => e.toJson()).toList()));

  void _onGroupsUpdated() {
    if (!mounted || _cat != 0 || _query.isNotEmpty) return;
    setState(() {
      _groups = _mangaCachedGroups;
      if (_groups.isNotEmpty) _loading = false;
    });
  }

  @override
  void initState() {
    super.initState();
    _progress = _readProgressMap(widget.store);
    _loadCloudFolders();
    _cloudUser = widget.store.preferences.getString('manga_cloud_user');
    _cloudCookie = widget.store.preferences.getString('manga_cloud_cookie');
    // 云收藏预加载缓存先上屏，点进秒开，后台再刷新最新。
    if (_cloudUser != null) {
      if (_cloudCachedItems.isEmpty) {
        _cloudCachedItems = _decodeComics(
          widget.store.preferences.getString('manga_cloud_cache'),
        );
      }
      if (_cloudCachedItems.isNotEmpty) {
        _cloudItems = _cloudCachedItems;
        _preloadCovers(_cloudItems.take(60));
      }
    }
    if (_cloudUser != null) _loginUser.text = _cloudUser!;
    _mangaGroupsVersion.addListener(_onGroupsUpdated);
    _scroll.addListener(() {
      if (_tab == 0 &&
          _scroll.position.pixels > _scroll.position.maxScrollExtent - 1600) {
        unawaited(_loadMore());
      }
    });
    // 先用启动预加载/持久缓存秒开；没有才现场加载。
    // 切走再回来 State 保活（AppShell IndexedStack），不重载。
    if (_mangaCachedGroups.isEmpty) {
      _mangaCachedGroups = _decodeGroups(
        widget.store.preferences.getString('manga_groups_cache_v4'),
      );
    }
    if (_mangaCachedGroups.isNotEmpty) {
      _groups = _mangaCachedGroups;
      _items = _groups.first.$2;
      _loading = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _preloadCovers(_groups.expand((g) => g.$2));
        // 后台刷新缓存供下次，不打扰当前显示、不转圈。
        unawaited(
          preloadMangaSection(widget.store, context).then((_) {
            if (mounted && _cat == 0 && _query.isEmpty) {
              setState(() => _groups = _mangaCachedGroups);
            }
          }),
        );
      });
    } else {
      unawaited(_load());
    }
  }

  @override
  void didUpdateWidget(_MangaSection old) {
    super.didUpdateWidget(old);
    if (widget.subTab == 1 && old.subTab != 1 && _cloudUser != null) {
      // 排第一个的文件夹默认加载该页；没文件夹才显示全部。
      _cloudFolderId = _cloudFolders.isEmpty ? null : _cloudFolders.first.id;
      // 启动预拉已到新数据就直接用；还没刷新过就后台刷（有缓存不转圈）。
      if (_cloudCachedItems.isNotEmpty &&
          !identical(_cloudItems, _cloudCachedItems)) {
        _cloudItems = _cloudCachedItems;
      }
      if (!_cloudRefreshed && !_cloudLoading) {
        unawaited(_loadCloudFavorites(silent: _cloudItems.isNotEmpty));
      }
    }
  }

  Future<void> _cloudLogin() async {
    final user = _loginUser.text.trim();
    final pass = _loginPass.text;
    if (user.isEmpty || pass.isEmpty) {
      setState(() => _cloudError = '请输入禁漫天堂账号和密码');
      return;
    }
    setState(() {
      _cloudLoading = true;
      _cloudError = null;
    });
    try {
      // Breeze API 登录，不连 18comic.vip 网页镜像。
      final cookie = await _jmApiLogin(user, pass);
      final items = await _fetchCloudFavorites(user, cookie);
      await widget.store.preferences.setString('manga_cloud_user', user);
      await widget.store.preferences.setString('manga_cloud_cookie', cookie);
      if (!mounted) return;
      _cloudCachedItems = items;
      await widget.store.preferences.setString(
        'manga_cloud_cache',
        jsonEncode(items.map((e) => e.toJson()).toList()),
      );
      if (!mounted) return;
      setState(() {
        _cloudUser = user;
        _cloudCookie = cookie;
        _cloudItems = items;
        _cloudRefreshed = true;
        _cloudLoading = false;
        _loginPass.clear();
      });
      _preloadCovers(items.take(60));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _cloudLoading = false;
        _cloudError = '登录失败：$e';
      });
    }
  }

  Future<List<_Comic>> _fetchCloudFavorites(String user, String cookie) =>
      _fetchCloudFavoritesApi(cookie);

  Future<void> _loadCloudFavorites({bool silent = false}) async {
    final user = _cloudUser;
    final cookie = _cloudCookie;
    if (user == null || cookie == null || _cloudLoading) return;
    setState(() {
      _cloudLoading = true;
      if (!silent) _cloudError = null;
    });
    try {
      final items = await _fetchCloudFavorites(user, cookie);
      _cloudCachedItems = items;
      await widget.store.preferences.setString(
        'manga_cloud_cache',
        jsonEncode(items.map((e) => e.toJson()).toList()),
      );
      if (!mounted) return;
      setState(() {
        _cloudItems = items;
        _cloudRefreshed = true;
        _cloudLoading = false;
        _cloudError = null;
      });
      _preloadCovers(items.take(60));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _cloudLoading = false;
        // 有预加载缓存时后台刷新失败不打扰，继续显示缓存。
        if (!silent || _cloudItems.isEmpty) _cloudError = '$e';
      });
    }
  }

  Future<void> _cloudLogout() async {
    await widget.store.preferences.remove('manga_cloud_user');
    await widget.store.preferences.remove('manga_cloud_cookie');
    await widget.store.preferences.remove('manga_cloud_cache');
    _cloudCachedItems = [];
    if (!mounted) return;
    setState(() {
      _cloudUser = null;
      _cloudCookie = null;
      _cloudItems = [];
      _cloudRefreshed = false;
      _cloudError = null;
    });
  }

  /// 右上角登录设置：登录/切换账号/退出登录。
  void _showCloudLoginSettings() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          20,
          20,
          20 + MediaQuery.viewInsetsOf(ctx).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              tr('禁漫天堂登录设置'),
              style: Theme.of(
                ctx,
              ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 6),
            Text(
              _cloudUser == null
                  ? tr('登录后云收藏显示你账号里已收藏的漫画')
                  : '${tr('当前账号')}：$_cloudUser',
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _loginUser,
              decoration: InputDecoration(
                hintText: tr('账号'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _loginPass,
              obscureText: true,
              decoration: InputDecoration(
                hintText: tr('密码'),
                border: const OutlineInputBorder(),
              ),
            ),
            if (_cloudError != null) ...[
              const SizedBox(height: 10),
              Text(
                _cloudError!,
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _cloudLoading
                  ? null
                  : () async {
                      Navigator.of(ctx).pop();
                      await _cloudLogin();
                    },
              icon: const Icon(Icons.login_rounded),
              label: Text(tr(_cloudUser == null ? '登录' : '重新登录')),
            ),
            if (_cloudUser != null)
              TextButton.icon(
                onPressed: () async {
                  Navigator.of(ctx).pop();
                  await _cloudLogout();
                },
                icon: const Icon(Icons.logout_rounded),
                label: Text(tr('退出登录')),
              ),
          ],
        ),
      ),
    );
  }

  void _loadCloudFolders() {
    final raw = widget.store.preferences.getString('manga_cloud_folders');
    if (raw == null || raw.isEmpty) return;
    try {
      _cloudFolders = [
        for (final e in jsonDecode(raw) as List)
          (
            id: '${(e as Map)['id']}',
            name: '${e['name']}',
            comicIds: [for (final i in (e['comicIds'] as List? ?? [])) '$i'],
          ),
      ];
      _cloudFolderId = _cloudFolders.isEmpty ? null : _cloudFolders.first.id;
    } catch (_) {}
  }

  Future<void> _saveCloudFolders() => widget.store.preferences.setString(
    'manga_cloud_folders',
    jsonEncode([
      for (final f in _cloudFolders)
        {'id': f.id, 'name': f.name, 'comicIds': f.comicIds},
    ]),
  );

  List<_Comic> get _cloudVisibleItems {
    final id = _cloudFolderId;
    if (id == null) return _cloudItems;
    for (final f in _cloudFolders) {
      if (f.id == id) {
        final byId = {for (final c in _cloudItems) c.id: c};
        return [
          for (final cid in f.comicIds)
            if (byId[cid] != null) byId[cid]!,
        ];
      }
    }
    return _cloudItems;
  }

  void _addComicsToFolder(String folderId, Iterable<String> comicIds) {
    final i = _cloudFolders.indexWhere((f) => f.id == folderId);
    if (i < 0) return;
    final f = _cloudFolders[i];
    final ids = [...f.comicIds];
    for (final cid in comicIds) {
      if (!ids.contains(cid)) ids.add(cid);
    }
    setState(() {
      _cloudFolders[i] = (id: f.id, name: f.name, comicIds: ids);
      _cloudFolderId = folderId;
    });
    unawaited(_saveCloudFolders());
  }

  Future<String?> _createCloudFolder() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('新建文件夹')),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(hintText: tr('文件夹名称')),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: Text(tr('新建')),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return null;
    final id = 'f${DateTime.now().millisecondsSinceEpoch}';
    setState(() {
      _cloudFolders = [
        ..._cloudFolders,
        (id: id, name: name, comicIds: <String>[]),
      ];
      _cloudFolderId = id;
    });
    unawaited(_saveCloudFolders());
    return id;
  }

  /// 勾选后添加：选已有文件夹，或新建一个再放进去。
  void _showAddSelectedToFolder() {
    if (_cloudSelectedIds.isEmpty) return;
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                '${tr('添加')} ${_cloudSelectedIds.length} ${tr('本到文件夹')}',
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
            for (final f in _cloudFolders)
              ListTile(
                leading: const Icon(Icons.folder_rounded),
                title: Text(f.name),
                subtitle: Text('${f.comicIds.length}'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _addComicsToFolder(f.id, _cloudSelectedIds);
                  setState(() {
                    _cloudSelecting = false;
                    _cloudSelectedIds.clear();
                  });
                },
              ),
            ListTile(
              leading: const Icon(Icons.create_new_folder_rounded),
              title: Text(tr('新建文件夹')),
              onTap: () async {
                Navigator.of(ctx).pop();
                final id = await _createCloudFolder();
                if (id == null) return;
                _addComicsToFolder(id, _cloudSelectedIds);
                if (mounted) {
                  setState(() {
                    _cloudSelecting = false;
                    _cloudSelectedIds.clear();
                  });
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 多选删除：在文件夹里=移出该文件夹（还在全部收藏）；
  /// 在「全部」=取消禁漫账号收藏（确认后逐本走 API，成功才本地移除）。
  Future<void> _deleteSelectedCloud() async {
    if (_cloudSelectedIds.isEmpty || _cloudDeleting) return;
    final ids = [..._cloudSelectedIds];
    final folderId = _cloudFolderId;
    final folder = folderId == null
        ? null
        : _cloudFolders.where((f) => f.id == folderId).firstOrNull;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          folder == null
              ? '${tr('取消收藏')} ${ids.length} ${tr('本')}？'
              : '${tr('移出文件夹')}「${folder.name}」${ids.length} ${tr('本')}？',
        ),
        content: Text(
          folder == null
              ? tr('将从禁漫天堂账号里取消收藏，本地文件夹里也会移除。')
              : tr('只移出这个文件夹，漫画还在全部收藏里。'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(tr('删除')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (folder != null) {
      final i = _cloudFolders.indexWhere((f) => f.id == folder.id);
      if (i >= 0) {
        final f = _cloudFolders[i];
        setState(() {
          _cloudFolders[i] = (
            id: f.id,
            name: f.name,
            comicIds: [
              for (final cid in f.comicIds)
                if (!ids.contains(cid)) cid,
            ],
          );
          _cloudSelecting = false;
          _cloudSelectedIds.clear();
        });
        unawaited(_saveCloudFolders());
      }
      return;
    }
    final cookie = _cloudCookie;
    if (cookie == null) {
      setState(() => _cloudError = '登录已失效，请重新登录');
      return;
    }
    setState(() => _cloudDeleting = true);
    final removed = <String>[];
    Object? firstError;
    for (final id in ids) {
      try {
        await _jmApiRemoveFavorite(cookie, id);
        removed.add(id);
      } catch (e) {
        firstError ??= e;
      }
    }
    if (!mounted) return;
    setState(() {
      _cloudDeleting = false;
      if (removed.isNotEmpty) {
        _cloudItems = [
          for (final c in _cloudItems)
            if (!removed.contains(c.id)) c,
        ];
        _cloudCachedItems = _cloudItems;
        _cloudFolders = [
          for (final f in _cloudFolders)
            (
              id: f.id,
              name: f.name,
              comicIds: [
                for (final cid in f.comicIds)
                  if (!removed.contains(cid)) cid,
              ],
            ),
        ];
        _cloudSelectedIds.removeAll(removed);
        if (_cloudSelectedIds.isEmpty) _cloudSelecting = false;
      }
    });
    if (removed.isNotEmpty) {
      unawaited(_saveCloudFolders());
      unawaited(
        widget.store.preferences.setString(
          'manga_cloud_cache',
          jsonEncode(_cloudItems.map((e) => e.toJson()).toList()),
        ),
      );
    }
    if (firstError != null && mounted) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tr('有漫画没删掉')),
          content: Text(
            '${tr('成功')} ${removed.length} ${tr('本，失败')} '
            '${ids.length - removed.length} ${tr('本')}：$firstError',
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(tr('知道了')),
            ),
          ],
        ),
      );
    }
  }

  Future<void> _deleteCloudFolder(int index) async {
    final folder = _cloudFolders[index];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${tr('删除文件夹')}「${folder.name}」？'),
        content: Text(tr('只删文件夹，里面的漫画还在全部收藏里。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(tr('删除')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _cloudFolders.removeWhere((f) => f.id == folder.id);
      if (_cloudFolderId == folder.id) {
        _cloudFolderId = _cloudFolders.isEmpty ? null : _cloudFolders.first.id;
      }
    });
    unawaited(_saveCloudFolders());
  }

  Widget _folderChip(
    String label,
    bool selected, {
    bool highlighted = false,
    VoidCallback? onDelete,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: highlighted
            ? scheme.primaryContainer
            : selected
            ? scheme.primary
            : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.folder_rounded,
            size: 16,
            color: selected && !highlighted ? scheme.onPrimary : null,
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: selected && !highlighted ? scheme.onPrimary : null,
            ),
          ),
          if (onDelete != null) ...[
            const SizedBox(width: 2),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onDelete,
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(
                  Icons.close_rounded,
                  size: 16,
                  color: selected && !highlighted ? scheme.onPrimary : null,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 落位弹性：放大一下再回弹，只动 Transform scale。
  void _pulseFolder(String id) {
    setState(() => _folderPulse = id);
    Future<void>.delayed(const Duration(milliseconds: 160), () {
      if (mounted && _folderPulse == id) {
        setState(() => _folderPulse = null);
      }
    });
  }

  /// 文件夹 chip 外层：拖漫画悬停放大吸入、拖文件夹排序让位偏移、落位脉冲。
  Widget _folderMotion({
    required String id,
    required List<Object?> cand,
    int? index,
    required Widget child,
  }) {
    final comicHover = cand.any((e) => e is _Comic);
    final from = cand.whereType<int>().firstOrNull;
    final shift = from == null || index == null
        ? 0.0
        : (from < index ? -0.22 : 0.22);
    return AnimatedSlide(
      offset: Offset(shift, 0),
      duration: const Duration(milliseconds: 130),
      curve: Curves.easeOutCubic,
      child: AnimatedScale(
        scale: _folderPulse == id
            ? 1.18
            : comicHover
            ? 1.12
            : from != null
            ? 1.06
            : 1,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutBack,
        child: child,
      ),
    );
  }

  /// 文件夹横排：点选切换；长按拖动排序（拖到第一个默认打开该页）；
  /// 漫画长按拖到文件夹上松手即放进去，拖到「全部」移出当前文件夹。
  Widget _cloudFolderBar() {
    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        children: [
          DragTarget<Object>(
            onWillAcceptWithDetails: (d) => d.data is _Comic,
            onAcceptWithDetails: (d) {
              final comic = d.data as _Comic;
              final cur = _cloudFolderId;
              if (cur != null) {
                final i = _cloudFolders.indexWhere((f) => f.id == cur);
                if (i >= 0) {
                  final f = _cloudFolders[i];
                  setState(() {
                    _cloudFolders[i] = (
                      id: f.id,
                      name: f.name,
                      comicIds: f.comicIds.where((e) => e != comic.id).toList(),
                    );
                  });
                  unawaited(_saveCloudFolders());
                }
              }
              setState(() => _cloudFolderId = null);
              _pulseFolder('all');
            },
            builder: (ctx, cand, _) => _folderMotion(
              id: 'all',
              cand: cand,
              child: GestureDetector(
                onTap: () => setState(() => _cloudFolderId = null),
                child: _folderChip(
                  tr('全部'),
                  _cloudFolderId == null,
                  highlighted: cand.isNotEmpty,
                ),
              ),
            ),
          ),
          for (var i = 0; i < _cloudFolders.length; i++) ...[
            const SizedBox(width: 8),
            DragTarget<Object>(
              onWillAcceptWithDetails: (d) =>
                  d.data is _Comic || (d.data is int && d.data != i),
              onAcceptWithDetails: (d) {
                if (d.data is _Comic) {
                  _addComicsToFolder(_cloudFolders[i].id, [
                    (d.data as _Comic).id,
                  ]);
                  _pulseFolder(_cloudFolders[i].id);
                } else if (d.data is int) {
                  final from = d.data as int;
                  setState(() {
                    final moved = _cloudFolders.removeAt(from);
                    _cloudFolders.insert(i, moved);
                    // 拖到第一个：默认加载该页。
                    if (i == 0) _cloudFolderId = moved.id;
                  });
                  unawaited(_saveCloudFolders());
                  _pulseFolder(_cloudFolders[i].id);
                }
              },
              builder: (ctx, cand, _) => _folderMotion(
                id: _cloudFolders[i].id,
                cand: cand,
                index: i,
                child: LongPressDraggable<Object>(
                  data: i,
                  delay: const Duration(milliseconds: 250),
                  feedback: Material(
                    color: Colors.transparent,
                    child: Transform.scale(
                      scale: 1.08,
                      child: _folderChip(_cloudFolders[i].name, true),
                    ),
                  ),
                  childWhenDragging: Opacity(
                    opacity: 0.35,
                    child: _folderChip(_cloudFolders[i].name, false),
                  ),
                  child: GestureDetector(
                    onTap: () =>
                        setState(() => _cloudFolderId = _cloudFolders[i].id),
                    child: _folderChip(
                      '${_cloudFolders[i].name} ${_cloudFolders[i].comicIds.length}',
                      _cloudFolderId == _cloudFolders[i].id,
                      highlighted: cand.isNotEmpty,
                      onDelete: () => unawaited(_deleteCloudFolder(i)),
                    ),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(width: 8),
          ActionChip(
            avatar: const Icon(Icons.create_new_folder_rounded, size: 18),
            label: Text(tr('新建文件夹')),
            onPressed: () => unawaited(_createCloudFolder()),
          ),
        ],
      ),
    );
  }

  Widget _cloudTab() {
    if (_cloudUser == null) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 96),
        children: [
          const Icon(Icons.cloud_outlined, size: 56),
          const SizedBox(height: 12),
          Text(
            tr('登录禁漫天堂账号'),
            textAlign: TextAlign.center,
            style: Theme.of(
              context,
            ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 6),
          Text(
            tr('登录后这里显示你账号里已收藏的漫画，右上角齿轮也能登录设置'),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _loginUser,
            decoration: InputDecoration(
              hintText: tr('账号'),
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _loginPass,
            obscureText: true,
            decoration: InputDecoration(
              hintText: tr('密码'),
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (_) => unawaited(_cloudLogin()),
          ),
          if (_cloudError != null) ...[
            const SizedBox(height: 10),
            Text(
              _cloudError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _cloudLoading ? null : () => unawaited(_cloudLogin()),
            icon: _cloudLoading
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.login_rounded),
            label: Text(tr('登录')),
          ),
        ],
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
          child: Row(
            children: [
              const Icon(Icons.cloud_done_rounded, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '$_cloudUser · ${tr('账号收藏')} ${_cloudItems.length}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              if (!_cloudSelecting)
                TextButton.icon(
                  onPressed: () => setState(() => _cloudSelecting = true),
                  icon: const Icon(
                    Icons.check_circle_outline_rounded,
                    size: 18,
                  ),
                  label: Text(tr('选择')),
                ),
              IconButton(
                tooltip: tr('刷新'),
                onPressed: _cloudLoading
                    ? null
                    : () => unawaited(_loadCloudFavorites()),
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
        ),
        if (_cloudSelecting)
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
            child: Row(
              children: [
                TextButton.icon(
                  onPressed: _cloudSelectedIds.isEmpty || _cloudDeleting
                      ? null
                      : _showAddSelectedToFolder,
                  icon: const Icon(Icons.folder_rounded, size: 18),
                  label: Text('${tr('添加到文件夹')}(${_cloudSelectedIds.length})'),
                ),
                TextButton.icon(
                  onPressed: _cloudSelectedIds.isEmpty || _cloudDeleting
                      ? null
                      : () => unawaited(_deleteSelectedCloud()),
                  icon: _cloudDeleting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.delete_outline_rounded, size: 18),
                  label: Text('${tr('删除')}(${_cloudSelectedIds.length})'),
                  style: TextButton.styleFrom(
                    foregroundColor: Theme.of(context).colorScheme.error,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: _cloudDeleting
                      ? null
                      : () => setState(() {
                          _cloudSelecting = false;
                          _cloudSelectedIds.clear();
                        }),
                  child: Text(tr('取消')),
                ),
              ],
            ),
          ),
        _cloudFolderBar(),
        Expanded(
          child: _cloudLoading && _cloudItems.isEmpty
              ? const Center(child: CircularProgressIndicator())
              : _cloudError != null && _cloudItems.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Text(_cloudError!, textAlign: TextAlign.center),
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: _showCloudLoginSettings,
                        icon: const Icon(Icons.settings_rounded),
                        label: Text(tr('重新登录')),
                      ),
                    ],
                  ),
                )
              : PullRefresh(
                  onRefresh: _loadCloudFavorites,
                  child: _grid(
                    _cloudVisibleItems,
                    emptyText: _cloudFolderId == null
                        ? '账号里还没有收藏漫画'
                        : '这个文件夹还是空的，长按漫画拖进来，或点选择添加',
                    cloud: true,
                  ),
                ),
        ),
      ],
    );
  }

  /// 本地收藏页：只显示本地收藏，阅读记录在「我的-最近观看」。
  Widget _localFavTab() {
    final shelf = _shelf;
    if (shelf.isEmpty) {
      return Center(child: Text(tr('收藏还是空的，点开漫画收藏吧')));
    }
    Widget section(String title, List<_Comic> items, String empty) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text(
            tr(title),
            style: Theme.of(
              context,
            ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
          ),
        ),
        if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(tr(empty)),
          )
        else
          _grid(items, emptyText: empty, shrinkWrap: true),
      ],
    );
    return ListView(
      padding: const EdgeInsets.only(bottom: 96),
      children: [section('本地收藏', shelf, '还没有本地收藏')],
    );
  }

  @override
  void dispose() {
    _mangaGroupsVersion.removeListener(_onGroupsUpdated);
    _search.dispose();
    _searchFocus.dispose();
    _loginUser.dispose();
    _loginPass.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String _pathFor(int page, {int? cat, String? query}) {
    final q = query ?? _query;
    if (q.isNotEmpty) {
      return '/search/photos?search_query=${Uri.encodeQueryComponent(q)}'
          '&main_tag=0&o=mr&page=$page';
    }
    final base = _mangaCats[cat ?? _cat].$2;
    return base.contains('?') ? '$base&page=$page' : '$base?page=$page';
  }

  Future<List<_Comic>> _fetchPage(int page, {int? cat, String? query}) =>
      _fetchMangaPath(_pathFor(page, cat: cat, query: query));

  Future<List<_Comic>> _fetchPath(String path) => _fetchMangaPath(path);

  List<_Comic> _seedForCat(int cat) {
    final name = _mangaCats[cat].$1;
    for (final g in _groups) {
      if ((name == '韩漫' && g.$1 == '韩漫更新')) {
        return g.$2;
      }
    }
    // 各分区独立：没有同类种子就空着等真数据，绝不用别的分区顶替。
    return [];
  }

  Future<void> _load({bool silent = false, bool force = false}) async {
    // 下拉刷新强制重新请求失败封面、清失败标记。
    if (force) _mangaCoverRetryEpoch.value++;
    final gen = ++_loadGen;
    final cat = _cat;
    final query = _query;
    bool stale() => !mounted || gen != _loadGen;
    final cacheKey = query.isNotEmpty ? 'q:$query' : 'cat$cat';
    // 已加载过的分类/搜索：直接用缓存，不重新加载（下拉刷新才 force）。
    if (!force && (cat != 0 || query.isNotEmpty)) {
      final cached = _mangaCatCache[cacheKey];
      if (cached != null && cached.isNotEmpty) {
        setState(() {
          _items = cached;
          _loading = false;
          _error = null;
          _page = 1;
        });
        _preloadCovers(cached.take(24));
        return;
      }
    }
    if (!force && cat == 0 && query.isEmpty && _groups.isNotEmpty) {
      setState(() => _loading = false);
      return;
    }
    // 下拉刷新（force 且当前分类已有内容）：保留已加载内容和
    // 分页进度，只拉第一页回来合并，不清空、不丢已加载页。
    final refreshing = force && _items.isNotEmpty && cat != 0;
    final keptItems = refreshing ? _items : const <_Comic>[];
    final keptPage = refreshing ? _page : 1;
    if (!silent) {
      // 切换分类/搜索：立刻清掉旧分类内容，显示骨架，绝不串内容。
      // force 刷新当前分类时保留当前内容。
      final cached = _mangaCatCache[cacheKey];
      setState(() {
        if (!refreshing && (cat != 0 || query.isNotEmpty)) {
          // 没缓存也先用推荐分组里同类内容顶上，绝不转圈/空白，
          // 真数据回来立刻替换成该分类最新内容。
          _items = (cached != null && cached.isNotEmpty)
              ? cached
              : (query.isNotEmpty ? [] : _seedForCat(cat));
        }
        _loading = cat == 0 && query.isEmpty ? _groups.isEmpty : _items.isEmpty;
        _error = null;
        _page = keptPage;
      });
    } else {
      _page = keptPage;
    }
    try {
      if (cat == 0 && query.isEmpty) {
        // 分组逐个显示：哪个先回来先上屏，不等全部。
        await Future.wait([
          for (final g in _mangaGroups)
            _fetchPath(g.$2)
                .then((items) {
                  _mergeMangaGroup(
                    _mangaGroupTitle(g.$1),
                    items.take(12).toList(),
                  );
                  final title = _mangaGroupTitle(g.$1);
                  // 刷新推荐不覆盖分区页预加载：已预拉两页的缓存
                  // 比这里第一页长，覆盖会让点进分区重新加载。
                  final kept = _mangaGroupPageCache[title];
                  if (kept == null || items.length >= kept.length) {
                    _mangaGroupPageCache[title] = items;
                    _mangaGroupPageLoaded[title] = 1;
                  }
                  _persistGroupPages(widget.store);
                  if (stale()) return;
                  setState(() {
                    _groups = _mangaCachedGroups;
                    _loading = false;
                    _error = null;
                  });
                  _preloadCovers(items);
                })
                .catchError((_) {}),
        ]);
        if (stale()) return;
        if (_groups.isEmpty) throw StateError('empty');
        _mangaCachedGroups = _groups;
        unawaited(
          widget.store.preferences.setString(
            'manga_groups_cache_v4',
            _encodeGroups(_groups),
          ),
        );
        return;
      }
      final fetched = await _fetchPage(1, cat: cat, query: query);
      if (stale()) return;
      // 刷新合并：新第一页在前，已加载后续分页保留在后面，
      // 不重排已看内容、封面走缓存。
      final items = refreshing
          ? [
              ...fetched,
              for (final comic in keptItems)
                if (!fetched.any((e) => e.id == comic.id)) comic,
            ]
          : fetched;
      _mangaCatCache[cacheKey] = items;
      unawaited(
        widget.store.preferences.setString(
          'manga_cats_cache_v4',
          jsonEncode({
            for (final e in _mangaCatCache.entries)
              e.key: [for (final c in e.value) c.toJson()],
          }),
        ),
      );
      setState(() {
        _items = items;
        _loading = false;
        _error = null;
      });
      _preloadCovers(items.take(24));
    } catch (e) {
      if (stale() || silent) return;
      // 有当前分类缓存内容时失败不清空。
      if ((cat == 0 && query.isEmpty && _groups.isNotEmpty) ||
          _items.isNotEmpty) {
        setState(() => _loading = false);
        return;
      }
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loading || _loadingMore || _error != null) return;
    _loadingMore = true;
    final gen = _loadGen;
    final cat = _cat;
    final query = _query;
    try {
      final items = await _fetchPage(_page + 1, cat: cat, query: query);
      if (!mounted || gen != _loadGen) return;
      final ids = _items.map((e) => e.id).toSet();
      setState(() {
        _page++;
        _items = [..._items, ...items.where((e) => !ids.contains(e.id))];
      });
      _preloadCovers(items);
    } catch (_) {
      // 下一页失败不打扰已加载内容。
    } finally {
      _loadingMore = false;
    }
  }

  Future<void> _openComic(_Comic comic) async {
    final hist = _history.where((e) => e.id != comic.id).toList();
    await _writeList('manga_history', [comic, ...hist].take(60).toList());
    if (!mounted) return;
    // 根导航打开（同短剧详情）：壳层导航占位不再顶起底栏，
    // 开始阅读/收藏贴底、无大片空白。
    await Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) => _ComicDetailPage(
          store: widget.store,
          comic: comic,
          onSearchTag: (q) {
            setState(() {
              _query = q;
              _search.text = q;
              _cat = 0;
              _searchOpen = false;
            });
            widget.onSubTabChanged?.call(0);
            unawaited(_load());
          },
          isFavorite: () => _shelf.any((e) => e.id == comic.id),
          onToggleFavorite: () async {
            final shelf = _shelf;
            if (shelf.any((e) => e.id == comic.id)) {
              await _writeList(
                'manga_shelf',
                shelf.where((e) => e.id != comic.id).toList(),
              );
            } else {
              await _writeList('manga_shelf', [comic, ...shelf]);
            }
            if (mounted) setState(() {});
          },
        ),
      ),
    );
    if (mounted) {
      setState(() => _progress = _readProgressMap(widget.store));
    }
  }

  Widget _coverCard(_Comic c, {bool cloud = false, bool landscape = false}) {
    // 名字显示在图片下面，不挡封面；标题/进度预留固定高度，
    // 所有封面尺寸统一，不因标题一行两行忽大忽小。
    return RepaintBoundary(
      child: InkWell(
        onTap: cloud && _cloudSelecting
            ? () => setState(() {
                if (!_cloudSelectedIds.remove(c.id)) {
                  _cloudSelectedIds.add(c.id);
                }
              })
            : () => unawaited(_openComic(c)),
        borderRadius: BorderRadius.circular(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 漫画封面用原版大小：框按封面原图比例 112:150，
            // 图片完整显示不裁剪、不放大、不缩小变形，
            // 圆角 14，标题仍在封面下方。
            AspectRatio(
              aspectRatio: landscape ? 16 / 9 : 3 / 4,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: SizedBox.expand(
                      child: _maybeBlurCover(
                        context,
                        _MangaCover(
                          c.cover,
                          comicId: c.id,
                          // 竖版完整显示原封面，不裁剪；
                          // 横版切换保持原样不动。
                          contain: !landscape,
                        ),
                      ),
                    ),
                  ),
                  if (cloud && _cloudSelecting)
                    Positioned(
                      top: 6,
                      right: 6,
                      child: Icon(
                        _cloudSelectedIds.contains(c.id)
                            ? Icons.check_circle_rounded
                            : Icons.radio_button_unchecked_rounded,
                        color: _cloudSelectedIds.contains(c.id)
                            ? Theme.of(context).colorScheme.primary
                            : Colors.white,
                        shadows: const [Shadow(blurRadius: 6)],
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: 32,
              child: Text(
                c.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  height: 1.25,
                ),
              ),
            ),
            SizedBox(
              height: 13,
              child: switch (_progress[c.id]) {
                final prog? => Text(
                  '${tr('看到')} ${prog.label}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
                _ => null,
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 推荐分组「看全部」/标题：按 Breeze 进该分组的分区页（独立页面、
  /// 标题就是分组名、网格分页），不是切到搜索。数据仍走 API 域名池。
  void _openGroupMore(String title) {
    var path = '/albums?o=mr';
    for (final g in _mangaGroups) {
      if (_mangaGroupTitle(g.$1) == title) path = g.$2;
    }
    Navigator.of(
      context,
      rootNavigator: true,
    ).push(MaterialPageRoute<void>(builder: (_) => _groupPage(title, path)));
  }

  Widget _groupPage(String title, String path) {
    // 预加载缓存先上屏：启动已预拉前两页，点进来不转圈；
    // 没缓存也先用推荐排的 12 本顶上，后台补整页。
    var items = List<_Comic>.of(
      _mangaGroupPageCache[title] ??
          _mangaCachedGroups
              .where((g) => g.$1 == title)
              .map((g) => g.$2)
              .firstOrNull ??
          const <_Comic>[],
    );
    var page = _mangaGroupPageLoaded[title] ?? 0;
    var loading = false;
    var exhausted = false;
    var error = '';
    // 下一页提前预取：打开/每 append 一页就先把再下一页拉好+预热封面，
    // 滚到底直接接上，不等网络。
    Future<List<_Comic>?>? nextFuture;
    var nextPage = 0;
    void ensurePrefetch() {
      if (nextFuture != null || exhausted) return;
      final p = page + 1;
      nextPage = p;
      final sep = path.contains('?') ? '&' : '?';
      nextFuture = _fetchPath('$path${sep}page=$p')
          .then<List<_Comic>?>((got) {
            _preloadCovers(got.take(24));
            return got;
          })
          .catchError((_) {
            if (nextPage == p) nextFuture = null;
            return null;
          });
    }

    Future<void> loadMore(StateSetter setLocal) async {
      if (loading || exhausted) return;
      loading = true;
      try {
        ensurePrefetch();
        final got = await nextFuture;
        if (got == null) {
          // 预取失败：有内容不打扰，滚到底会重试；没内容才报错。
          if (items.isEmpty) error = 'empty';
        } else if (got.isEmpty) {
          exhausted = true;
        } else {
          page = nextPage;
          nextFuture = null;
          error = '';
          final ids = items.map((e) => e.id).toSet();
          items = [...items, ...got.where((e) => !ids.contains(e.id))];
          _mangaGroupPageCache[title] = items;
          _mangaGroupPageLoaded[title] = page;
          _persistGroupPages(widget.store);
          ensurePrefetch();
        }
      } catch (e) {
        if (items.isEmpty) error = '$e';
      }
      loading = false;
      if (mounted) setLocal(() {});
    }

    var kicked = false;
    return StatefulBuilder(
      builder: (context, setLocal) {
        if (!kicked) {
          kicked = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _preloadCovers(items.take(36));
            if (page == 0) {
              unawaited(loadMore(setLocal));
            } else {
              ensurePrefetch();
            }
          });
        }
        return Scaffold(
          appBar: GlassAppBar(title: Text(tr(title))),
          body: error.isNotEmpty && items.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(tr('漫画没加载出来')),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: () {
                          error = '';
                          nextFuture = null;
                          setLocal(() {});
                          unawaited(loadMore(setLocal));
                        },
                        child: Text(tr('重试')),
                      ),
                    ],
                  ),
                )
              : items.isEmpty
              ? const Center(child: CircularProgressIndicator())
              : NotificationListener<ScrollNotification>(
                  onNotification: (n) {
                    // 提前 1400px 预取/接上下一页，不滚到底才加载。
                    if (n.metrics.extentAfter < 1400) {
                      unawaited(loadMore(setLocal));
                    }
                    return false;
                  },
                  child: _grid(items, emptyText: '还没有内容', ownScroll: true),
                ),
        );
      },
    );
  }

  Widget _grouped() {
    return ValueListenableBuilder<bool>(
      valueListenable: coverLandscapeFor('manga'),
      builder: (context, landscape, _) => PullRefresh(
        onRefresh: () => _load(force: true),
        child: ListView.builder(
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: false,
          padding: const EdgeInsets.only(bottom: 96),
          // 预渲染上下分组，滚动时封面不反复重建闪烁。
          scrollCacheExtent: const ScrollCacheExtent.pixels(700),
          // 分组逐个回来时先占等高位置，内容不被顶得乱跳；
          // 加载结束仍没回来的分组才收起。
          itemCount: _mangaGroups.length,
          itemBuilder: (context, gi) {
            final title = _mangaGroupTitle(_mangaGroups[gi].$1);
            final items =
                _groups
                    .where((g) => g.$1 == title)
                    .map((g) => g.$2)
                    .firstOrNull ??
                const <_Comic>[];
            if (items.isEmpty) {
              if (!_loading && _mangaPreloadFuture == null) {
                return const SizedBox.shrink();
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 6, 10, 2),
                    child: Text(
                      tr(title),
                      style: const TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w800,
                        letterSpacing: .2,
                      ),
                    ),
                  ),
                  SizedBox(height: landscape ? 150 : 197),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 10, 2),
                  child: Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          onTap: () => _openGroupMore(title),
                          child: Text(
                            tr(title),
                            style: const TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.w800,
                              letterSpacing: .2,
                            ),
                          ),
                        ),
                      ),
                      InkWell(
                        onTap: () => _openGroupMore(title),
                        borderRadius: BorderRadius.circular(6),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 6,
                          ),
                          child: Text(
                            '${tr('看全部')} ›',
                            style: TextStyle(
                              fontSize: 13,
                              color: Theme.of(
                                context,
                              ).colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(
                  // 原版封面宽 110、高 110*150/112≈147，
                  // 加标题/进度区整排约 200，留 2 防溢出。
                  height: landscape ? 150 : 197,
                  child: ListView.separated(
                    addAutomaticKeepAlives: false,
                    addRepaintBoundaries: false,
                    scrollCacheExtent: const ScrollCacheExtent.pixels(800),
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 10),
                    itemBuilder: (context, i) {
                      return SizedBox(
                        width: landscape ? 168 : 110,
                        child: _coverCard(items[i], landscape: landscape),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _grid(
    List<_Comic> items, {
    required String emptyText,
    bool shrinkWrap = false,
    bool cloud = false,
    bool ownScroll = false,
  }) {
    if (items.isEmpty) {
      return Center(child: Text(tr(emptyText)));
    }
    return ValueListenableBuilder<bool>(
      valueListenable: coverLandscapeFor('manga'),
      builder: (context, landscape, _) => GridView.builder(
        shrinkWrap: shrinkWrap,
        physics: shrinkWrap ? const NeverScrollableScrollPhysics() : null,
        controller: _tab == 0 && !shrinkWrap && !ownScroll ? _scroll : null,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
        scrollCacheExtent: const ScrollCacheExtent.pixels(700),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: landscape ? 2 : 3,
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          // 竖版：封面按原图 112:150 + 标题/进度区，
          // 卡宽约 113 时整卡高约 205，比例约 0.55。
          childAspectRatio: landscape ? 1.25 : 0.565,
        ),
        itemCount: items.length,
        itemBuilder: (context, i) {
          final card = _coverCard(items[i], cloud: cloud, landscape: landscape);
          if (!cloud || _cloudSelecting) return card;
          // 云收藏：长按拖漫画到上方文件夹松手放进去。
          return LongPressDraggable<Object>(
            data: items[i],
            delay: const Duration(milliseconds: 250),
            feedback: Material(
              color: Colors.transparent,
              child: SizedBox(
                width: 96,
                height: 150,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: _MangaCover(items[i].cover, comicId: items[i].id),
                ),
              ),
            ),
            childWhenDragging: Opacity(opacity: 0.35, child: card),
            child: card,
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      // 右滑/返回不切分区，留在当前分区（用左上角箭头切换）。
      onPopInvokedWithResult: (didPop, _) {},
      child: Scaffold(
        body: SafeArea(
          top: false,
          bottom: false,
          child: Column(
            children: [
              // 标题行+搜索+分类栏共用一整块顶部玻璃，颜色统一，
              // 分类栏不再单独一块玻璃出现色差带；上滑跟导航一起隐藏。
              HideTopOnScroll(
                frosted: false,
                child: TopGlass(
                  extendToStatusBar: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      PageHeader(
                        title: tr('漫画'),
                        titleTrailing: const SectionArrow(),
                        actions: [
                          if (_tab == 1)
                            IconButton(
                              style: IconButton.styleFrom(
                                padding: EdgeInsets.zero,
                                minimumSize: const Size(40, 40),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                visualDensity: VisualDensity.compact,
                              ),
                              tooltip: tr('禁漫天堂登录设置'),
                              icon: const Icon(Icons.settings_rounded),
                              onPressed: _showCloudLoginSettings,
                            ),
                          _blurToggleButton(context, widget.store),
                          IconButton(
                            style: IconButton.styleFrom(
                              padding: EdgeInsets.zero,
                              minimumSize: const Size(40, 40),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              visualDensity: VisualDensity.compact,
                            ),
                            icon: const Icon(Icons.search_rounded),
                            onPressed: () {
                              setState(() => _searchOpen = !_searchOpen);
                              if (_searchOpen) {
                                WidgetsBinding.instance.addPostFrameCallback(
                                  (_) => _searchFocus.requestFocus(),
                                );
                              } else {
                                _searchFocus.unfocus();
                              }
                            },
                          ),
                          CoverLayoutToggleButton(moduleKey: 'manga'),
                        ],
                      ),
                      if (_searchOpen)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                          child: SearchBar(
                            controller: _search,
                            focusNode: _searchFocus,
                            textInputAction: TextInputAction.search,
                            hintText: tr('搜索漫画'),
                            leading: const Icon(Icons.search_rounded),
                            trailing: [
                              if (_query.isNotEmpty)
                                IconButton(
                                  icon: const Icon(Icons.close_rounded),
                                  onPressed: () {
                                    _search.clear();
                                    setState(() {
                                      _query = '';
                                      _searchOpen = false;
                                    });
                                    FocusManager.instance.primaryFocus
                                        ?.unfocus();
                                    unawaited(_load());
                                  },
                                ),
                            ],
                            onSubmitted: (v) {
                              // 搜索后自动收起键盘和搜索框，直接看结果。
                              FocusManager.instance.primaryFocus?.unfocus();
                              setState(() {
                                _query = v.trim();
                                _searchOpen = false;
                                _cat = 0;
                              });
                              widget.onSubTabChanged?.call(0);
                              unawaited(_load());
                            },
                          ),
                        )
                      else if (_query.isNotEmpty && _tab == 0)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 8, 4),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '${tr('搜索')}：$_query',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: tr('清除搜索'),
                                icon: const Icon(Icons.close_rounded),
                                onPressed: () {
                                  _search.clear();
                                  setState(() => _query = '');
                                  unawaited(_load());
                                },
                              ),
                            ],
                          ),
                        ),
                      if (_tab == 0)
                        // 分类栏与标题行同属顶部整片透明背景，固定透明度。
                        TopGlass(
                          extendToStatusBar: false,
                          child: SizedBox(
                            height: 46,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              // 分类栏同步跟手：按下即拖，不慢半拍。
                              dragStartBehavior: DragStartBehavior.down,
                              physics: const ClampingScrollPhysics(),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                              ),
                              itemCount: _mangaCats.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(width: 22),
                              itemBuilder: (context, i) {
                                final selected = _cat == i && _query.isEmpty;
                                final scheme = Theme.of(context).colorScheme;
                                return InkWell(
                                  onTap: () {
                                    FocusManager.instance.primaryFocus
                                        ?.unfocus();
                                    setState(() {
                                      _cat = i;
                                      _query = '';
                                      _search.clear();
                                      _searchOpen = false;
                                    });
                                    // 点过去立刻显示该分类缓存，并刷新成最新内容。
                                    unawaited(_load(force: true));
                                  },
                                  // 横杠与字体颜色共用同一 factor 同步动画（140ms），
                                  // 横杠只动 Transform/Opacity。
                                  child: TweenAnimationBuilder<double>(
                                    tween: Tween(end: selected ? 1.0 : 0.0),
                                    duration: const Duration(milliseconds: 140),
                                    curve: Curves.easeOutCubic,
                                    builder: (context, f, _) => Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        Text(
                                          tr(_mangaCats[i].$1),
                                          style: TextStyle(
                                            fontSize: 17,
                                            fontWeight: selected
                                                ? FontWeight.w800
                                                : FontWeight.w600,
                                            color: Color.lerp(
                                              scheme.onSurfaceVariant,
                                              scheme.primary,
                                              f,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Opacity(
                                          opacity: f,
                                          child: Transform.scale(
                                            scaleX: .4 + .6 * f,
                                            child: Container(
                                              width: 26,
                                              height: 3,
                                              decoration: BoxDecoration(
                                                color: scheme.primary,
                                                borderRadius:
                                                    BorderRadius.circular(2),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: switch (_tab) {
                  1 => _cloudTab(),
                  2 => _localFavTab(),
                  _ =>
                    _loading
                        ? GridView.builder(
                            padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
                            gridDelegate:
                                const SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: 3,
                                  crossAxisSpacing: 10,
                                  mainAxisSpacing: 14,
                                  childAspectRatio: 0.62,
                                ),
                            itemCount: 12,
                            itemBuilder: (_, _) => ClipRRect(
                              borderRadius: BorderRadius.circular(14),
                              child: ColoredBox(
                                color: Theme.of(
                                  context,
                                ).colorScheme.surfaceContainerHighest,
                              ),
                            ),
                          )
                        : _error != null
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.cloud_off_rounded, size: 48),
                                const SizedBox(height: 12),
                                Text(tr('漫画没加载出来')),
                                const SizedBox(height: 6),
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 24,
                                  ),
                                  child: Text(
                                    _error!,
                                    textAlign: TextAlign.center,
                                  ),
                                ),
                                const SizedBox(height: 16),
                                FilledButton.icon(
                                  onPressed: () => unawaited(_load()),
                                  icon: const Icon(Icons.refresh_rounded),
                                  label: Text(tr('重试')),
                                ),
                              ],
                            ),
                          )
                        : (_cat == 0 && _query.isEmpty && _groups.isNotEmpty)
                        ? _grouped()
                        : PullRefresh(
                            onRefresh: () => _load(force: true),
                            child: _grid(_items, emptyText: '没有找到漫画'),
                          ),
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ComicDetailPage extends StatefulWidget {
  const _ComicDetailPage({
    required this.store,
    required this.comic,
    required this.isFavorite,
    required this.onToggleFavorite,
    this.onSearchTag,
  });
  final LocalStore store;
  final _Comic comic;
  final bool Function() isFavorite;
  final Future<void> Function() onToggleFavorite;

  /// 点作者/标签进行搜索（回到漫画分区按该词搜索）。
  final ValueChanged<String>? onSearchTag;
  @override
  State<_ComicDetailPage> createState() => _ComicDetailPageState();
}

class _ComicDetailPageState extends State<_ComicDetailPage>
    with SingleTickerProviderStateMixin {
  bool _loading = true;
  // 上滑顶栏跟手隐藏、下滑回来、回顶自动显示（同首页头顶）。
  late final _topHidden = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );

  @override
  void dispose() {
    _topHidden.dispose();
    super.dispose();
  }

  bool _onDetailScroll(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    if (n.metrics.pixels <= 0) {
      // 同值不赋值：AnimationController.value 无条件通知，
      // 已隐藏/已显示时每帧赋值会让顶栏 AnimatedBuilder
      // 跟着滚动逐帧重建。
      if (_topHidden.value != 0) _topHidden.value = 0;
    } else if (n is ScrollUpdateNotification && n.scrollDelta != null) {
      _topHidden.stop();
      final next = (_topHidden.value + n.scrollDelta! / 56).clamp(0.0, 1.0);
      if (next != _topHidden.value) _topHidden.value = next;
    } else if (n is ScrollEndNotification) {
      _topHidden.animateTo(
        _topHidden.value > .5 ? 1 : 0,
        curve: Curves.easeOutCubic,
      );
    }
    return false;
  }

  String? _error;
  List<String> _authors = [];
  List<String> _tags = [];
  String _description = '';
  List<String> _chapters = []; // photo ids

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    // 先走 Breeze 同款 API 直连，失败再网页镜像竞速。
    try {
      final d = await _jmApiGet('/album', {'id': widget.comic.id});
      List<String> strs(Object? v) => [
        if (v is List)
          for (final e in v)
            if ('$e'.trim().isNotEmpty) '$e'.trim(),
      ];
      final series = [
        if (d['series'] is List)
          for (final e in d['series'] as List)
            if (e is Map && '${e['sort']}' != '0') '${e['id']}',
      ];
      if (!mounted) return;
      setState(() {
        _authors = strs(d['author']);
        _tags = strs(d['tags']);
        _description = '${d['description'] ?? ''}';
        _chapters = series.isEmpty ? [widget.comic.id] : series;
        _loading = false;
        _error = null;
      });
      _prefetchFirstChapter();
      return;
    } catch (_) {}
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final html = await _fetchMangaHtml('/album/${widget.comic.id}');
        List<String> blockLinks(String label) {
          final out = <String>[];
          for (final m in RegExp(
            r'<div class="tag-block">(.*?)</div>',
            dotAll: true,
          ).allMatches(html)) {
            final body = m.group(1)!;
            if (!body.contains(label)) continue;
            for (final a in RegExp(
              r'href="/search/photos\?search_query=[^"]*"[^>]*>([^<]+)</a>',
            ).allMatches(body)) {
              final t = _unescape(a.group(1)!);
              if (t.isNotEmpty && !out.contains(t)) out.add(t);
            }
            if (out.isNotEmpty) break;
          }
          return out;
        }

        final authors = blockLinks('作者');
        var tags = blockLinks('分類標籤');
        if (tags.isEmpty) tags = blockLinks('分类标签');
        final desc =
            RegExp(r'敘述：([^<]+)').firstMatch(html)?.group(1)?.trim() ??
            RegExp(r'叙述：([^<]+)').firstMatch(html)?.group(1)?.trim() ??
            '';
        final chapters = <String>[];
        for (final m in RegExp(r'href="/photo/(\d+)"').allMatches(html)) {
          final id = m.group(1)!;
          if (!chapters.contains(id)) chapters.add(id);
        }
        if (chapters.isEmpty) throw StateError('no chapters');
        if (!mounted) return;
        setState(() {
          _authors = authors;
          _tags = tags;
          _description = _unescape(desc);
          _chapters = chapters;
          _loading = false;
        });
        _prefetchFirstChapter();
        return;
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  _ReadProgress? get _progress =>
      _readProgressMap(widget.store)[widget.comic.id];

  /// 详情页预取要读的那话图片列表+前 4 页，点进去直接出图不白屏。
  void _prefetchFirstChapter() {
    if (_chapters.isEmpty) return;
    final prog = _progress;
    final idx = (prog != null && prog.chapter < _chapters.length)
        ? prog.chapter
        : 0;
    final photoId = _chapters[idx];
    final startPage = prog?.page ?? 0;
    unawaited(() async {
      try {
        final imgs = await _fetchChapterImagesCached(photoId);
        for (var i = startPage; i < imgs.length && i < startPage + 4; i++) {
          unawaited(() async {
            try {
              await _loadReaderImage(imgs[i], photoId);
            } catch (_) {}
          }());
        }
      } catch (_) {}
    }());
  }

  void _read(String photoId, int index, {int page = 0}) {
    unawaited(() async {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => _ComicReaderPage(
            store: widget.store,
            comic: widget.comic,
            photoId: photoId,
            chapterIndex: index,
            initialPage: page,
            chapters: _chapters,
            isFavorite: widget.isFavorite,
            onToggleFavorite: widget.onToggleFavorite,
          ),
        ),
      );
      if (mounted) setState(() {}); // 回来刷新继续阅读进度
    }());
  }

  @override
  Widget build(BuildContext context) {
    final fav = widget.isFavorite();
    final surface = Theme.of(context).colorScheme.surface;
    // 三区详情顶栏一致：无重复标题，右上收藏书签+刷新（同短剧）。
    final topBar = GlassAppBar(
      actions: [
        Builder(
          builder: (btn) => IconButton(
            tooltip: tr(fav ? '已收藏' : '收藏'),
            icon: Icon(
              fav ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
            ),
            onPressed: () async {
              flyCoverToDock(
                btn,
                dockId: 'nav-manga-shelf',
                adding: !fav,
                cover: _MangaCover(
                  widget.comic.cover,
                  comicId: widget.comic.id,
                ),
              );
              await widget.onToggleFavorite();
              if (mounted) setState(() {});
            },
          ),
        ),
        IconButton(
          tooltip: tr('刷新'),
          icon: const Icon(Icons.refresh_rounded),
          onPressed: _loading
              ? null
              : () {
                  setState(() {
                    _loading = true;
                    _error = null;
                  });
                  unawaited(_load());
                },
        ),
        const SizedBox(width: 4),
      ],
    );
    return Scaffold(
      // 脚手架透明：封面未淡入前透出全局自定义背景，不垫白底闪白。
      backgroundColor: Colors.transparent,
      extendBodyBehindAppBar: true,
      // 开始阅读/收藏拉到底部：与短剧详情同款整宽底栏+高按钮。
      bottomNavigationBar: Material(
        color: Theme.of(context).colorScheme.surface,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            8,
            16,
            10 + MediaQuery.viewPaddingOf(context).bottom,
          ),
          child: SizedBox(
            height: 52,
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _chapters.isEmpty
                        ? null
                        : () {
                            final prog = _progress;
                            if (prog != null &&
                                _chapters.contains(prog.photoId)) {
                              _read(
                                prog.photoId,
                                _chapters.indexOf(prog.photoId),
                                page: prog.page,
                              );
                            } else {
                              _read(_chapters.first, 0);
                            }
                          },
                    icon: const Icon(Icons.menu_book_rounded),
                    label: Text(
                      _progress == null
                          ? tr('开始阅读')
                          : '${tr('继续阅读')} ${_progress!.label}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Builder(
                    builder: (btn) => OutlinedButton.icon(
                      onPressed: () async {
                        flyCoverToDock(
                          btn,
                          dockId: 'nav-manga-shelf',
                          adding: !fav,
                          cover: _MangaCover(
                            widget.comic.cover,
                            comicId: widget.comic.id,
                          ),
                        );
                        await widget.onToggleFavorite();
                        if (mounted) setState(() {});
                      },
                      icon: Icon(
                        fav
                            ? Icons.bookmark_rounded
                            : Icons.bookmark_border_rounded,
                      ),
                      label: Text(tr(fav ? '已收藏' : '收藏')),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      body: Stack(
        children: [
          // 封面模糊背景：整屏铺满模糊封面+底色渐变，渐变在
          // 屏内提前融成纯底色，背景连贯无截断横线（固定高度
          // 截断会在截断处留一条线）。同短剧详情 CoverBackdrop：
          // 先缩到 160x90 小图再模糊（sigma 24/5）放大铺满，
          // 样子不变，模糊只算小图不算全屏，返回不卡。
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRect(
                      child: FittedBox(
                        fit: BoxFit.cover,
                        child: SizedBox(
                          width: 160,
                          height: 90,
                          child: ImageFiltered(
                            imageFilter: ui.ImageFilter.blur(
                              sigmaX: 4.8,
                              sigmaY: 4.8,
                              tileMode: ui.TileMode.clamp,
                            ),
                            child: _MangaCover(
                              widget.comic.cover,
                              comicId: widget.comic.id,
                              backdrop: true,
                            ),
                          ),
                        ),
                      ),
                    ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            surface.withValues(alpha: .30),
                            surface.withValues(alpha: .62),
                            surface.withValues(alpha: .92),
                            surface,
                            surface,
                          ],
                          stops: const [0, .28, .5, .68, 1],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // 滚动内容裁剪在状态栏下沿：滑到时间下面自动隐藏，
          // 不与时间电量重合；背景整屏不变、无横线。
          Positioned(
            top: statusBarInset(context),
            left: 0,
            right: 0,
            bottom: 0,
            child: ClipRect(
              child: NotificationListener<ScrollNotification>(
                onNotification: _onDetailScroll,
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _error != null
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(tr('详情没加载出来')),
                            const SizedBox(height: 8),
                            Text(_error!, textAlign: TextAlign.center),
                            const SizedBox(height: 16),
                            FilledButton(
                              onPressed: () {
                                setState(() {
                                  _loading = true;
                                  _error = null;
                                });
                                unawaited(_load());
                              },
                              child: Text(tr('重试')),
                            ),
                          ],
                        ),
                      )
                    : ListView(
                        // 详情下方不留大片空白：底部内边距收紧。顶部让出
                        // 状态栏+顶栏（模糊背景延伸到顶栏后面）。
                        padding: const EdgeInsets.fromLTRB(
                          16,
                          kToolbarHeight + 8,
                          16,
                          12,
                        ),
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(14),
                                child: _MangaCover(
                                  widget.comic.cover,
                                  width: 112,
                                  // 不定死高度：按封面原比例自适应，
                                  // 完整显示、无上下白边、不裁切。
                                  contain: true,
                                  comicId: widget.comic.id,
                                ),
                              ),
                              const SizedBox(width: 16),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      widget.comic.title,
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleLarge
                                          ?.copyWith(
                                            fontWeight: FontWeight.w800,
                                          ),
                                    ),
                                    if (_authors.isNotEmpty) ...[
                                      const SizedBox(height: 12),
                                      Wrap(
                                        spacing: 8,
                                        runSpacing: 8,
                                        children: [
                                          for (final a in _authors)
                                            _searchChip(a),
                                        ],
                                      ),
                                    ],
                                    if (_tags.isNotEmpty) ...[
                                      const SizedBox(height: 10),
                                      Wrap(
                                        spacing: 8,
                                        runSpacing: 8,
                                        children: [
                                          for (final t in _tags) _searchChip(t),
                                        ],
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                          if (_description.isNotEmpty) ...[
                            const SizedBox(height: 22),
                            Text(
                              _description,
                              style: Theme.of(
                                context,
                              ).textTheme.bodyLarge?.copyWith(height: 1.5),
                            ),
                          ],
                          const SizedBox(height: 14),
                          Text(
                            tr('章节'),
                            style: Theme.of(context).textTheme.titleLarge
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                          const SizedBox(height: 2),
                          for (var i = 0; i < _chapters.length; i++) ...[
                            ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              title: Text(
                                '${tr('第')}${i + 1}${tr('话')}',
                                style: const TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              subtitle: _progress?.photoId == _chapters[i]
                                  ? Text(
                                      '${tr('看到这里')} · ${_progress!.label}',
                                      style: TextStyle(
                                        color: Theme.of(
                                          context,
                                        ).colorScheme.primary,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    )
                                  : null,
                              trailing: Icon(
                                _progress?.photoId == _chapters[i]
                                    ? Icons.bookmark_rounded
                                    : Icons.chevron_right_rounded,
                                color: _progress?.photoId == _chapters[i]
                                    ? Theme.of(context).colorScheme.primary
                                    : null,
                              ),
                              onTap: () => _read(
                                _chapters[i],
                                i,
                                page: _progress?.photoId == _chapters[i]
                                    ? _progress!.page
                                    : 0,
                              ),
                            ),
                          ],
                        ],
                      ),
              ),
            ),
          ),
          // 顶栏浮层：上滑跟手隐藏（在状态栏下沿被裁掉，不压
          // 时间电量）、下滑回来；内容位置不变、不跳动。
          Positioned(
            top: statusBarInset(context),
            left: 0,
            right: 0,
            child: AnimatedBuilder(
              animation: _topHidden,
              child: MediaQuery.removePadding(
                context: context,
                removeTop: true,
                child: SizedBox(height: kToolbarHeight, child: topBar),
              ),
              builder: (context, child) {
                final v = _topHidden.value.clamp(0.0, 1.0);
                return ClipRect(
                  child: Align(
                    alignment: Alignment.topCenter,
                    heightFactor: 1 - v,
                    child: FractionalTranslation(
                      translation: Offset(0, -v),
                      child: ExcludeFocus(
                        excluding: v >= 1,
                        child: IgnorePointer(ignoring: v >= 1, child: child),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 作者/标签小方块，点进行搜索。
  Widget _searchChip(String label) {
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          widget.onSearchTag?.call(label);
          Navigator.of(context).pop();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          child: Text(
            label,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
        ),
      ),
    );
  }
}

/// 章节图片列表缓存：详情页预取、阅读页直接命中，点进去不白等。
final _chapterImagesCache = <String, Future<List<String>>>{};

Future<List<String>> _fetchChapterImagesCached(String photoId) {
  return _chapterImagesCache.putIfAbsent(photoId, () async {
    try {
      final d = await _jmApiGet('/chapter', {'id': photoId, 'skip': ''});
      final imgs = [
        if (d['images'] is List)
          for (final e in d['images'] as List)
            '$_jmImageBase/media/photos/$photoId/$e',
      ];
      if (imgs.isNotEmpty) return imgs;
    } catch (_) {}
    Object? last;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final html = await _fetchMangaHtml('/photo/$photoId');
        final imgs = <String>[];
        for (final m in RegExp(
          r'https://[^"]+/media/photos/\d+/[^"]+\.(?:webp|jpg)',
        ).allMatches(html)) {
          final u = m.group(0)!;
          if (!imgs.contains(u)) imgs.add(u);
        }
        if (imgs.isNotEmpty) return imgs;
        last = StateError('no images');
      } catch (e) {
        last = e;
      }
    }
    _chapterImagesCache.remove(photoId);
    throw last ?? StateError('load failed');
  });
}

class _ComicReaderPage extends StatefulWidget {
  const _ComicReaderPage({
    required this.store,
    required this.comic,
    required this.photoId,
    required this.chapterIndex,
    this.initialPage = 0,
    required this.chapters,
    required this.isFavorite,
    required this.onToggleFavorite,
  });
  final LocalStore store;
  final _Comic comic;
  final String photoId;
  final int chapterIndex;
  final int initialPage;
  final List<String> chapters;
  final bool Function() isFavorite;
  final Future<void> Function() onToggleFavorite;
  @override
  State<_ComicReaderPage> createState() => _ComicReaderPageState();
}

class _ComicReaderPageState extends State<_ComicReaderPage> {
  bool _loading = true;
  String? _error;
  List<String> _images = [];
  // 无缝衔接：下一话图片直接接在本话后面，下滑就进下一话，不用点按钮。
  List<int> _imgChapter = []; // 每张图属于第几话
  final _chapterStarts = <int, int>{}; // 话 -> 在 _images 中的起始下标
  final _chapterTotals = <int, int>{}; // 话 -> 本话总页数
  final _loadedChapters = <int>{};
  bool _appendingNext = false;
  List<GlobalKey> _itemKeys = [];
  final _scroll = ScrollController();
  int _currentPage = 0;
  bool _userScrolled = false;
  Timer? _saveTimer;
  bool _controlsVisible = false; // 点击屏幕显示/隐藏阅读控件
  double _brightness = 1; // 阅读亮度（黑色遮罩调暗，持久化）

  int get _curChapter => _imgChapter.isEmpty
      ? widget.chapterIndex
      : _imgChapter[_currentPage.clamp(0, _imgChapter.length - 1)];
  int get _pageInChapter => _currentPage - (_chapterStarts[_curChapter] ?? 0);
  int get _chapterTotal => _chapterTotals[_curChapter] ?? _images.length;
  String get _chapterLabel => '${tr('第')}${_curChapter + 1}${tr('话')}';

  @override
  void initState() {
    super.initState();
    _currentPage = widget.initialPage;
    _brightness =
        widget.store.preferences.getDouble('manga_reader_brightness') ?? 1;
    _scroll.addListener(_onScroll);
    unawaited(_load());
  }

  @override
  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    _saveProgress(); // 退出时保存最后看到的页
    _scroll.dispose();
    super.dispose();
  }

  void _saveProgress() {
    if (_images.isEmpty) return;
    unawaited(
      _saveReadProgress(
        widget.store,
        widget.comic,
        _ReadProgress(
          photoId: widget.chapters[_curChapter],
          chapter: _curChapter,
          page: _pageInChapter.clamp(0, _chapterTotal - 1),
          pageCount: _chapterTotal,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        ),
      ),
    );
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), _saveProgress);
  }

  /// 当前页 = 第一张底部还在屏幕上半部以下的图片。
  double _lastScrollOffset = -9999;
  void _onScroll() {
    if (_images.isEmpty || !_scroll.hasClients) return;
    // 滚动事件每帧都来：位移太小不重算，避免全表扫描卡帧。
    final offset = _scroll.position.pixels;
    if ((offset - _lastScrollOffset).abs() < 24) return;
    _lastScrollOffset = offset;
    var page = _currentPage;
    // 只扫当前页附近，不扫全表（话越接越长，全扫越来越卡）。
    final from = (_currentPage - 3).clamp(0, _itemKeys.length);
    for (var i = from; i < _itemKeys.length; i++) {
      final ctx = _itemKeys[i].currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      if (top + box.size.height > 140) {
        page = i;
        break;
      }
      page = i;
    }
    if (page != _currentPage) {
      setState(() => _currentPage = page);
      _scheduleSave();
      // 从下一页起预加载 12 页窗口，翻到直接出图又不爆内存
      // （此前从 +8 页才开始预加载，紧挨着的下几页没人提前下，
      // 滑到就是空白转圈）。
      final ahead = page + 1;
      if (ahead < _images.length) {
        unawaited(
          _preloadRange(
            ahead,
            (page + 13).clamp(0, _images.length),
            _imgChapter[ahead.clamp(0, _imgChapter.length - 1)],
          ),
        );
      }
    }
    // 快翻到末尾就把下一话接上，下滑无缝进下一集。
    if (page >= _images.length - 8) unawaited(_appendNextChapter());
  }

  Future<List<String>> _fetchChapterImages(String photoId) =>
      _fetchChapterImagesCached(photoId);

  /// 把下一话图片接在当前列表末尾（只接一次），并预加载它的前几页。
  Future<void> _appendNextChapter() async {
    if (_appendingNext || _disposed) return;
    final next =
        (_loadedChapters.isEmpty
            ? widget.chapterIndex
            : _loadedChapters.reduce((a, b) => a > b ? a : b)) +
        1;
    if (next >= widget.chapters.length || _loadedChapters.contains(next)) {
      return;
    }
    _appendingNext = true;
    try {
      final imgs = await _fetchChapterImages(widget.chapters[next]);
      if (!mounted || _disposed) return;
      final start = _images.length;
      setState(() {
        _chapterStarts[next] = start;
        _chapterTotals[next] = imgs.length;
        _loadedChapters.add(next);
        _images = [..._images, ...imgs];
        _imgChapter = [..._imgChapter, ...List.filled(imgs.length, next)];
        _itemKeys = [
          ..._itemKeys,
          for (var i = 0; i < imgs.length; i++) GlobalKey(),
        ];
      });
      unawaited(_preloadRange(start, start + 8, next));
    } catch (_) {
      // 接不上不打扰，翻到底再重试。
    } finally {
      _appendingNext = false;
    }
  }

  Future<void> _load() async {
    Object? last;
    for (var attempt = 0; attempt < 1; attempt++) {
      try {
        final imgs = await _fetchChapterImages(widget.photoId);
        if (!mounted) return;
        final start = widget.initialPage.clamp(0, imgs.length - 1);
        setState(() {
          _images = imgs;
          _imgChapter = List.filled(imgs.length, widget.chapterIndex);
          _chapterStarts[widget.chapterIndex] = 0;
          _chapterTotals[widget.chapterIndex] = imgs.length;
          _loadedChapters.add(widget.chapterIndex);
          _itemKeys = [for (var i = 0; i < imgs.length; i++) GlobalKey()];
          _currentPage = start;
          _loading = false;
        });
        _saveProgress();
        // 首图优先：先只下当前页，1 秒后再预加载后面与下一话，
        // 不抢首图带宽/拼图槽位，点进去直接出图。
        unawaited(_preloadRange(start, start + 1, widget.chapterIndex));
        Future<void>.delayed(const Duration(milliseconds: 300), () {
          if (_disposed) return;
          unawaited(_preloadChapter(start + 1));
          unawaited(_appendNextChapter());
        });
        if (start > 0) _restorePosition(start);
        return;
      } catch (e) {
        last = e;
      }
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _error = '$last';
    });
  }

  bool _disposed = false;

  /// 后台预加载窗口内图片（当前页往后优先，限并发 3），含切片拼图。
  Future<void> _preloadChapter(int start) async {
    // 只预加载当前页往后 15 页窗口，整话全解码会爆内存卡死；
    // 往下翻时 _onScroll 会继续往后预加载。
    final end = _chapterTotals[widget.chapterIndex] ?? _images.length;
    await _preloadRange(start, (start + 20).clamp(0, end), widget.chapterIndex);
  }

  Future<void> _preloadRange(int from, int to, int chapter) async {
    var next = from;
    Future<void> worker() async {
      while (!_disposed && next < to && next < _images.length) {
        final url = _images[next++];
        try {
          await _loadReaderImage(url, widget.chapters[chapter]);
        } catch (_) {
          // 单页预加载失败不打扰，翻到时再现场加载。
        }
      }
    }

    // 并发 2：阅读图大，多路并行互相抢带宽反而每页都慢/超时。
    await Future.wait([for (var i = 0; i < 2; i++) worker()]);
  }

  /// 回到上次看到的页：先按占位高度估跳，再精确对齐该页顶部；
  /// 图片陆续加载高度变化后补对齐一次（用户已手动滑动则不再打扰）。
  void _restorePosition(int page) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final width = MediaQuery.sizeOf(context).width;
      final est = (page * width * 1.35).clamp(
        0.0,
        _scroll.position.maxScrollExtent,
      );
      _scroll.jumpTo(est);
      WidgetsBinding.instance.addPostFrameCallback((_) => _alignToPage(page));
      Timer(const Duration(milliseconds: 600), () {
        if (!_userScrolled) _alignToPage(page);
      });
    });
  }

  void _alignToPage(int page) {
    if (!mounted || page >= _itemKeys.length) return;
    final ctx = _itemKeys[page].currentContext;
    if (ctx == null) return;
    unawaited(
      Scrollable.ensureVisible(ctx, alignment: 0, duration: Duration.zero),
    );
  }

  void _goChapter(int index) {
    if (index < 0 || index >= widget.chapters.length) return;
    _saveProgress();
    unawaited(
      Navigator.of(context).pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => _ComicReaderPage(
            store: widget.store,
            comic: widget.comic,
            photoId: widget.chapters[index],
            chapterIndex: index,
            chapters: widget.chapters,
            isFavorite: widget.isFavorite,
            onToggleFavorite: widget.onToggleFavorite,
          ),
        ),
      ),
    );
  }

  void _jumpToPage(int page) {
    if (_images.isEmpty) return;
    final target =
        (_chapterStarts[_curChapter] ?? 0) + page.clamp(0, _chapterTotal - 1);
    setState(() => _currentPage = target);
    _userScrolled = false;
    _restorePosition(target);
    _scheduleSave();
  }

  Widget _controlsBar() {
    final fav = widget.isFavorite();
    final hasPrev = _curChapter > 0;
    final hasNext = _curChapter < widget.chapters.length - 1;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Material(
        color: Colors.black.withValues(alpha: 0.78),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      '${_pageInChapter + 1}',
                      style: const TextStyle(color: Colors.white),
                    ),
                    Expanded(
                      child: Slider(
                        value: _pageInChapter
                            .clamp(0, _chapterTotal - 1)
                            .toDouble(),
                        min: 0,
                        max: (_chapterTotal - 1).clamp(1, 1 << 30).toDouble(),
                        divisions: _chapterTotal > 1 ? _chapterTotal - 1 : null,
                        onChanged: _chapterTotal > 1
                            ? (v) => setState(
                                () => _currentPage =
                                    (_chapterStarts[_curChapter] ?? 0) +
                                    v.round(),
                              )
                            : null,
                        onChangeEnd: _chapterTotal > 1
                            ? (v) => _jumpToPage(v.round())
                            : null,
                      ),
                    ),
                    Text(
                      '$_chapterTotal',
                      style: const TextStyle(color: Colors.white),
                    ),
                  ],
                ),
                Row(
                  children: [
                    TextButton.icon(
                      onPressed: hasPrev
                          ? () => _goChapter(_curChapter - 1)
                          : null,
                      icon: const Icon(Icons.skip_previous_rounded),
                      label: Text(tr('上一话')),
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        disabledForegroundColor: Colors.white38,
                      ),
                    ),
                    Builder(
                      builder: (btn) => IconButton(
                        tooltip: tr(fav ? '已收藏' : '收藏'),
                        onPressed: () async {
                          flyCoverToDock(
                            btn,
                            dockId: 'nav-manga-shelf',
                            adding: !fav,
                            cover: _MangaCover(
                              widget.comic.cover,
                              comicId: widget.comic.id,
                            ),
                          );
                          await widget.onToggleFavorite();
                          if (mounted) setState(() {});
                        },
                        icon: Icon(
                          fav
                              ? Icons.bookmark_rounded
                              : Icons.bookmark_border_rounded,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    const Icon(
                      Icons.brightness_6_rounded,
                      color: Colors.white,
                      size: 20,
                    ),
                    Expanded(
                      child: Slider(
                        value: _brightness,
                        min: 0.3,
                        max: 1,
                        onChanged: (v) => setState(() => _brightness = v),
                        onChangeEnd: (v) => unawaited(
                          widget.store.preferences.setDouble(
                            'manga_reader_brightness',
                            v,
                          ),
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: hasNext
                          ? () => _goChapter(_curChapter + 1)
                          : null,
                      icon: const Icon(Icons.skip_next_rounded),
                      label: Text(tr('下一话')),
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        disabledForegroundColor: Colors.white38,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 顶栏跟底部控件一起点按显隐；正文延伸到顶栏下，
    // 显隐时内容不跳动。加载/出错时保留顶栏方便返回。
    final showTopBar = _controlsVisible || _loading || _error != null;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: showTopBar
          ? GlassAppBar(
              title: Text(
                '$_chapterLabel · ${widget.comic.title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            )
          : null,
      body: _loading
          ? Stack(
              fit: StackFit.expand,
              children: [
                _MangaCover(widget.comic.cover, comicId: widget.comic.id),
                const ColoredBox(color: Color(0x66000000)),
                const Center(child: CircularProgressIndicator()),
              ],
            )
          : _error != null
          ? Center(child: Text(_error!, textAlign: TextAlign.center))
          : Stack(
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () =>
                      setState(() => _controlsVisible = !_controlsVisible),
                  child: NotificationListener<ScrollStartNotification>(
                    onNotification: (n) {
                      if (n.dragDetails != null) _userScrolled = true;
                      return false;
                    },
                    child: ListView.builder(
                      // 全屏阅读头顶不留一片：去掉列表默认的状态栏
                      // 顶部内边距，图片直接顶到屏幕最上方。
                      padding: EdgeInsets.zero,
                      controller: _scroll,
                      // 大缓存区+保活：上下翻动已看页不销毁、不重新加载。
                      scrollCacheExtent: const ScrollCacheExtent.pixels(800),
                      itemCount: _images.length,
                      itemBuilder: (context, i) {
                        // 预加载只走 _preloadRange 限并发通道；
                        // 以前每 build 一页就无上限并发下后面 6 页，
                        // 抢带宽/CPU 是阅读卡顿来源之一。
                        return RepaintBoundary(
                          child: _ScrambledImage(
                            key: _itemKeys[i],
                            url: _images[i],
                            photoId: widget.chapters[_imgChapter[i]],
                          ),
                        );
                      },
                    ),
                  ),
                ),
                if (_brightness < 1)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: ColoredBox(
                        color: Colors.black.withValues(
                          alpha: (1 - _brightness) * 0.75,
                        ),
                      ),
                    ),
                  ),
                // 左下角实时页数：第几页 / 共多少页（控件展开时隐藏，避免重叠）。
                if (!_controlsVisible)
                  Positioned(
                    left: 12,
                    bottom: 16,
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '$_chapterLabel · ${tr('第')} ${_pageInChapter + 1} '
                          '${tr('页')} / ${tr('共')} $_chapterTotal ${tr('页')}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),
                // 阅读进度条：随翻页实时走，可直接点/拉跳页
                // （命中区加高到 28，细条仍贴底）；控件展开时让位。
                if (!_controlsVisible && _chapterTotal > 0)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: LayoutBuilder(
                      builder: (context, box) {
                        int pageAt(double dx) =>
                            ((dx / box.maxWidth).clamp(0.0, 1.0) *
                                    _chapterTotal)
                                .floor()
                                .clamp(0, _chapterTotal - 1);

                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapDown: (d) =>
                              _jumpToPage(pageAt(d.localPosition.dx)),
                          // 拉动时只更新页码/进度，松手才跳，避免反复跳页卡顿。
                          onHorizontalDragUpdate: (d) => setState(
                            () => _currentPage =
                                (_chapterStarts[_curChapter] ?? 0) +
                                pageAt(d.localPosition.dx),
                          ),
                          onHorizontalDragEnd: (_) =>
                              _jumpToPage(_pageInChapter),
                          child: SizedBox(
                            height: 28,
                            child: Align(
                              alignment: Alignment.bottomCenter,
                              child: LinearProgressIndicator(
                                value: ((_pageInChapter + 1) / _chapterTotal)
                                    .clamp(0.0, 1.0),
                                minHeight: 3,
                                backgroundColor: Colors.black.withValues(
                                  alpha: 0.25,
                                ),
                                valueColor: AlwaysStoppedAnimation(
                                  Theme.of(context).colorScheme.primary,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                if (_controlsVisible) _controlsBar(),
              ],
            ),
    );
  }
}

/// 阅读页图片缓存：字节走磁盘缓存（后台退出重进不重下），
/// 最终拼好的图留内存（上下翻动不重拼），同图只加载一次。
final _readerImageCache = <String, Future<ui.Image>>{};
final _readerImageReady = <String, ui.Image>{};

/// 最近一页宽高比：占位高度按它估，图片到后不跳动、滚动更顺。
double _readerAspectHint = 1.35;

// 解码+拼图限并发 2：下载可以多路，拼图吃 CPU/GPU 不限流会卡帧。
int _readerComposeRunning = 0;
final _readerComposeWaiters = <Completer<void>>[];

Future<T> _withReaderComposeSlot<T>(Future<T> Function() fn) async {
  if (_readerComposeRunning >= 2) {
    final waiter = Completer<void>();
    _readerComposeWaiters.add(waiter);
    await waiter.future;
  }
  _readerComposeRunning++;
  try {
    return await fn();
  } finally {
    _readerComposeRunning--;
    if (_readerComposeWaiters.isNotEmpty) {
      _readerComposeWaiters.removeAt(0).complete();
    }
  }
}

Future<ui.Image> _loadReaderImage(String url, [String photoId = '']) {
  final hit = _readerImageCache[url];
  if (hit != null) return hit;
  final future = () async {
    // 阅读图字节不进封面内存缓存（每页几百 KB，160 张会吃掉上百 MB）；
    // 磁盘缓存照常存，重进读盘。失败退避重试 3 次（此前只试
    // 一次，失败就永久转圈）。
    Uint8List? bytes;
    for (var attempt = 0; attempt < 3 && bytes == null; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(Duration(milliseconds: 800 * attempt));
      }
      bytes = await _loadCoverBytes(url, remember: false, reader: true);
    }
    if (bytes == null) throw StateError('download failed');
    final data = bytes;
    return _withReaderComposeSlot(() async {
      // 必须按原图尺寸解码再拼切片：先缩到 1080 宽会把切片边界
      // 一起缩放错位，每条切片差几像素，就是截图里的横线乱码。
      final codec = await ui.instantiateImageCodec(data);
      final frame = await codec.getNextFrame();
      final raw = frame.image;
      try {
        final slices = photoId.isEmpty ? 0 : _mangaSliceCount(photoId, url);
        final composed = await _composeReaderImage(raw, slices);
        _readerImageReady[url] = composed;
        if (composed.width > 0) {
          _readerAspectHint = composed.height / composed.width;
        }
        return composed;
      } finally {
        raw.dispose();
      }
    });
  }();
  _readerImageCache[url] = future;
  // 最多留 16 页拼好的图防内存爆卡死（磁盘字节还在，重进秒拼）。
  while (_readerImageCache.length > 16) {
    final oldest = _readerImageCache.keys.first;
    if (oldest == url) break;
    _readerImageCache.remove(oldest);
    _readerImageReady.remove(oldest);
  }
  unawaited(
    future.catchError((Object e) {
      _readerImageCache.remove(url);
      _readerImageReady.remove(url);
      throw e;
    }),
  );
  return future;
}

/// Breeze 禁漫插件同款切片数：scramble_id=220980 之前不切，
/// 268850 之前固定 10，之后按 md5(photoId+文件名) 末字符算，
/// 421926 之前 %10、之后 %8（注意是 < 不是 <=，差一整页乱序）。
int _mangaSliceCount(String photoId, String url) {
  final aid = int.tryParse(photoId) ?? 0;
  if (aid < 220980) return 0;
  if (aid < 268850) return 10;
  var name = url.split('?').first.split('/').last;
  name = Uri.decodeComponent(name).split('.').first;
  final digest = md5.convert(utf8.encode('$aid$name')).toString();
  final x = digest.codeUnitAt(digest.length - 1);
  return (aid < 421926 ? x % 10 : x % 8) * 2 + 2;
}

/// 原尺寸 1:1 拼切片（余数并入第一片，与插件算法一致），
/// 拼完整图后再整体缩到 1080 宽缓存显示，不在切片边界上缩放。
Future<ui.Image> _composeReaderImage(ui.Image src, int slices) async {
  final w = src.width;
  final h = src.height;
  ui.Image composed;
  if (slices <= 1) {
    composed = src.clone();
  } else {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final paint = Paint()
      ..filterQuality = FilterQuality.none
      ..isAntiAlias = false;
    final base = h ~/ slices;
    final remainder = h % slices;
    for (var i = 0; i < slices; i++) {
      final int srcY;
      final int srcH;
      final int dstY;
      if (i == 0) {
        srcH = base + remainder;
        srcY = h - srcH;
        dstY = 0;
      } else {
        srcH = base;
        srcY = h - base * (i + 1) - remainder;
        dstY = base * i + remainder;
      }
      canvas.drawImageRect(
        src,
        Rect.fromLTWH(0, srcY.toDouble(), w.toDouble(), srcH.toDouble()),
        Rect.fromLTWH(0, dstY.toDouble(), w.toDouble(), srcH.toDouble()),
        paint,
      );
    }
    final picture = recorder.endRecording();
    composed = await picture.toImage(w, h);
    picture.dispose();
  }
  const maxWidth = 1080;
  if (w <= maxWidth) return composed;
  final outH = (h * maxWidth / w).round();
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawImageRect(
    composed,
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Rect.fromLTWH(0, 0, maxWidth.toDouble(), outH.toDouble()),
    Paint()..filterQuality = FilterQuality.medium,
  );
  final picture = recorder.endRecording();
  final scaled = await picture.toImage(maxWidth, outH);
  picture.dispose();
  composed.dispose();
  return scaled;
}

/// 还原禁漫图片切片：按 photoId 与文件名算切片数，纵向切片逆序拼回。
class _ScrambledImage extends StatefulWidget {
  const _ScrambledImage({super.key, required this.url, required this.photoId});
  final String url;
  final String photoId;
  @override
  State<_ScrambledImage> createState() => _ScrambledImageState();
}

class _ScrambledImageState extends State<_ScrambledImage> {
  ui.Image? _image;
  Uint8List? _rawBytes;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    // 已拼好的页同步直接出图，上下翻回不闪占位、不重拼；
    // 不再全页保活，翻远的页释放，省内存不卡死。
    _image = _readerImageReady[widget.url];
    if (_image == null) unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final image = await _loadReaderImage(widget.url, widget.photoId);
      if (!mounted) return;
      setState(() {
        _image = image;
        _failed = false;
      });
    } catch (_) {
      // 解码/拼图失败时原图兜底（走阅读图下载链换镜像重试）。
      final bytes = await _loadCoverBytes(
        widget.url,
        remember: false,
        reader: true,
      );
      if (!mounted) return;
      setState(() {
        _rawBytes = bytes;
        _failed = bytes == null;
      });
    }
  }

  void _retry() {
    setState(() => _failed = false);
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    final img = _image;
    final raw = _rawBytes;
    if (raw != null) {
      return Image.memory(raw, fit: BoxFit.fitWidth);
    }
    if (_failed) {
      // 失败不再无限转圈：显示重试，点一下换域名重新请求。
      return LayoutBuilder(
        builder: (context, constraints) => SizedBox(
          height: constraints.maxWidth * _readerAspectHint,
          child: ColoredBox(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.broken_image_outlined,
                    size: 40,
                    color: Theme.of(context).colorScheme.outline,
                  ),
                  const SizedBox(height: 8),
                  Text(tr('这一页加载失败')),
                  const SizedBox(height: 8),
                  FilledButton.tonal(
                    onPressed: _retry,
                    child: Text(tr('点击重试')),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    if (img == null) {
      // 灰底占位（接近一页高度），不转圈、加载完不跳动。
      return LayoutBuilder(
        builder: (context, constraints) => SizedBox(
          height: constraints.maxWidth * _readerAspectHint,
          child: ColoredBox(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: const Center(child: CircularProgressIndicator()),
          ),
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        // 高度向上取整，避免页与页之间留 1px 背景横线。
        final h = (w * img.height / img.width).ceilToDouble();
        return CustomPaint(size: Size(w, h), painter: _WholeImagePainter(img));
      },
    );
  }
}

/// 整图一次绘制（切片已预先无缝拼好），没有接缝横线。
class _WholeImagePainter extends CustomPainter {
  _WholeImagePainter(this.image);
  final ui.Image image;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      Paint()..filterQuality = FilterQuality.medium,
    );
  }

  @override
  bool shouldRepaint(_WholeImagePainter old) => old.image != image;
}

// ---------------- 动漫（Han1meViewer 式原生界面，非网页版） ----------------

class _AnimeVideo {
  const _AnimeVideo(
    this.id,
    this.title,
    this.cover,
    this.meta, {
    this.duration = '',
    this.views = '',
    this.artist = '',
    this.uploadTime = '',
    this.coverPortrait = '',
  });
  final String id;
  final String title;
  final String cover;
  final String meta;
  final String duration;
  final String views;
  final String artist;
  final String uploadTime;
  // 竖向封面（与横向 cover 是两张源图）；缺失时回退横图裁剪。
  final String coverPortrait;
  Map<String, String> toJson() => {
    'id': id,
    'title': title,
    'cover': cover,
    'meta': meta,
    'duration': duration,
    'views': views,
    'artist': artist,
    'uploadTime': uploadTime,
    'coverPortrait': coverPortrait,
  };
  // 旧缓存里可能存着 &nbsp; 等字面实体，读出时清洗再显示。
  static _AnimeVideo fromJson(Map<String, dynamic> j) => _AnimeVideo(
    j['id'] as String,
    _unescape(j['title'] as String),
    _sanitizeAnimeCover(j['cover'] as String),
    _unescape((j['meta'] as String?) ?? ''),
    duration: _unescape((j['duration'] as String?) ?? ''),
    views: _unescape((j['views'] as String?) ?? ''),
    artist: _unescape((j['artist'] as String?) ?? ''),
    uploadTime: _unescape((j['uploadTime'] as String?) ?? ''),
    coverPortrait: _sanitizeAnimeCover((j['coverPortrait'] as String?) ?? ''),
  );
}

/// 横竖封面实测（hanime123 源站，2026-12-18 实测）：
/// 竖图 = /image/cover/ID.jpg（268x394，genre 行出现）；
/// 横图 = `/image/thumbnail/IDl.jpg`（640x360，sort 行出现），
/// 详情页另有 `thumbnail/IDh.jpg`（1024x576）。
/// CDN secure 令牌绑定确切路径：改后缀（h/v/l 互换）或去掉
/// secure 一律 403。故绝不推导不存在的后缀，只用 HTML 里
/// 真实出现的地址；同一部在不同分组出现横/竖图时按 id 合并。
bool _isAnimePortraitUrl(String u) => u.contains('/image/cover/');
bool _isAnimeLandscapeUrl(String u) => u.contains('/image/thumbnail/');

/// 清洗旧缓存坏地址：2.0.88 推导的 `thumbnail/<id>v.jpg` 不存在
/// （secure 令牌对不上，必 403），读出时丢弃不再显示破图。
/// Han1meViewer CdnHostRewriter 原样移植：vdownload.hembed.com
/// 被移动按 SNI 封锁，改写到同 CDN 备用域名
/// 1497203185.rsc.cdn77.org（同证书、secure 签名不绑 Host）。
String _rewriteAnimeCdnHost(String u) =>
    u.replaceFirst('://vdownload.hembed.com/', '://1497203185.rsc.cdn77.org/');

String _sanitizeAnimeCover(String u) =>
    RegExp(r'thumbnail/\d+v\.').hasMatch(u) ? '' : _rewriteAnimeCdnHost(u);

/// Han1meViewer 图片加载：Coil/OkHttp 无 Referer 拦截，UA 为
/// 浏览器 UA（其 USER_AGENT 常量）。Flutter Image.network 默认
/// Dart UA 会被封面 CDN 拒（实测无浏览器 UA 返回 403），
/// 故所有动漫封面请求带浏览器 UA + 直连 Referer。
/// 动漫头像：走动漫模块客户端下载（按勾选分流），不用 Image.network。
class _AnimeAvatar extends StatelessWidget {
  const _AnimeAvatar({required this.url});
  final String url;

  Future<Uint8List?> _load() async {
    try {
      final req = await _animeClient.getUrl(Uri.parse(url));
      _animeImageHeaders.forEach(req.headers.set);
      final resp = await req.close().timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        await resp.drain<void>().catchError((_) {});
        return null;
      }
      return await resp
          .fold<BytesBuilder>(BytesBuilder(), (b, c) => b..add(c))
          .then((b) => b.takeBytes());
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _load(),
    builder: (context, snapshot) {
      final bytes = snapshot.data;
      if (bytes == null) return const SizedBox(width: 24, height: 24);
      return Image.memory(
        bytes,
        width: 24,
        height: 24,
        fit: BoxFit.cover,
        cacheWidth: 100,
      );
    },
  );
}

const _animeImageHeaders = {
  'Referer': 'https://www.hanime123.one/enter',
  'User-Agent':
      'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/149.0.0.0 Mobile Safari/537.36',
};

/// 动漫封面磁盘+内存字节缓存（同漫画封面套路，2.0.91 补齐）：
/// 此前动漫封面走 Image.network 无磁盘缓存，Flutter 解码缓存
/// 只有 200 张/64MB 且与短剧/漫画共用，预热的封面很快被挤出，
/// 上下滑动/切分区/重启就重新下载——用户反馈「没有提前加载、
/// 滑回来还要重新加载」真因。现封面下载一次落盘，内存留字节，
/// 显示组件同步命中内存、异步命中磁盘，都不走网络。
/// 缓存键用去掉 secure 令牌的规范地址（host+path，含 id 与
/// 横/竖类型）：令牌每次抓取可能变化，带令牌做键会次次未命中。
String _animeCoverKey(String url) {
  final u = _rewriteAnimeCdnHost(url.trim());
  final uri = Uri.tryParse(u);
  if (uri == null || uri.host.isEmpty) return u;
  return '${uri.scheme}://${uri.host}${uri.path}';
}

Directory? _animeCoverDirCache;
final _animeCoverDiskIndex = <String>{};
final _animeCoverBytesCache = <String, Uint8List>{};
final _animeCoverInFlight = <String, Future<Uint8List?>>{};
bool _animeCoverPruned = false;

Future<Directory> _animeCoverDir() async {
  final cached = _animeCoverDirCache;
  if (cached != null) return cached;
  final base = await getApplicationSupportDirectory();
  final dir = Directory('${base.path}/covers/anime_covers');
  if (!await dir.exists()) await dir.create(recursive: true);
  _indexCoverDir(dir, _animeCoverDiskIndex);
  if (!_animeCoverPruned) {
    _animeCoverPruned = true;
    unawaited(_pruneAnimeCoverDisk(dir));
  }
  return _animeCoverDirCache = dir;
}

/// 磁盘缓存上限 256MB，超了按最旧先删到 192MB（后台一次）。
Future<void> _pruneAnimeCoverDisk(Directory dir) async {
  try {
    final files = <(File, int, DateTime)>[];
    var total = 0;
    await for (final e in dir.list()) {
      if (e is! File) continue;
      final st = await e.stat();
      files.add((e, st.size, st.modified));
      total += st.size;
    }
    if (total <= 256 << 20) return;
    files.sort((a, b) => a.$3.compareTo(b.$3));
    for (final f in files) {
      if (total <= 192 << 20) break;
      total -= f.$2;
      unawaited(f.$1.delete().catchError((_) => f.$1));
    }
  } catch (_) {}
}

void _rememberAnimeCover(String key, Uint8List bytes) {
  // LRU：命中/写入都移到队尾，内存最多留 320 张字节（约 8MB）。
  _animeCoverBytesCache.remove(key);
  _animeCoverBytesCache[key] = bytes;
  while (_animeCoverBytesCache.length > 600) {
    _animeCoverBytesCache.remove(_animeCoverBytesCache.keys.first);
  }
}

Uint8List? _animeCoverMemoryHit(String url) {
  final key = _animeCoverKey(url);
  final hit = _animeCoverBytesCache.remove(key);
  if (hit == null) return null;
  _animeCoverBytesCache[key] = hit;
  return hit;
}

File? _animeCoverFileSync(String url) {
  final dir = _animeCoverDirCache;
  if (dir == null) return null;
  final name = '${md5.convert(utf8.encode(_animeCoverKey(url)))}.img';
  if (!_animeCoverDiskIndex.contains(name)) return null;
  final file = File('${dir.path}/$name');
  return file.existsSync() ? file : null;
}

/// 读封面字节：内存 -> 磁盘 -> 网络（带浏览器 UA+Referer，
/// 与此前 Image.network 完全一致的请求头）。同图并发只下一次。
Future<Uint8List?> _loadAnimeCoverBytes(String url) {
  final key = _animeCoverKey(url);
  final hit = _animeCoverMemoryHit(url);
  if (hit != null) return Future.value(hit);
  final flying = _animeCoverInFlight[key];
  if (flying != null) return flying;
  final future = () async {
    try {
      final dir = await _animeCoverDir();
      final file = File('${dir.path}/${md5.convert(utf8.encode(key))}.img');
      if (await file.exists() && await file.length() > 0) {
        final bytes = await file.readAsBytes();
        if (_looksLikeImage(bytes)) {
          _animeCoverDiskIndex.add(file.path.split('/').last);
          _rememberAnimeCover(key, bytes);
          return bytes;
        }
        unawaited(file.delete().catchError((_) => file));
      }
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final req = await _animeClient.getUrl(
            Uri.parse(_rewriteAnimeCdnHost(url)),
          );
          _animeImageHeaders.forEach(req.headers.set);
          req.headers.set(HttpHeaders.acceptHeader, 'image/*');
          final resp = await req.close().timeout(const Duration(seconds: 15));
          if (resp.statusCode != 200) {
            await resp.drain<void>().catchError((_) {});
            // 403/404 是 secure 令牌过期/链接失效（云端实测坏令牌
            // 必 403、新链接 30/30 为 200），重试同一死链接无用，
            // 立即返回由上层刷新新链接；5xx 才退避重试。
            if (resp.statusCode == 403 || resp.statusCode == 404) {
              return null;
            }
            if (attempt == 0) {
              await Future<void>.delayed(const Duration(milliseconds: 600));
            }
            continue;
          }
          final bytes = await resp
              .fold<BytesBuilder>(BytesBuilder(), (b, c) => b..add(c))
              .then((b) => b.takeBytes())
              .timeout(const Duration(seconds: 15));
          if (!_looksLikeImage(bytes)) continue;
          _rememberAnimeCover(key, bytes);
          try {
            await file.writeAsBytes(bytes, flush: true);
            _animeCoverDiskIndex.add(file.path.split('/').last);
          } catch (_) {}
          return bytes;
        } catch (_) {
          if (attempt == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 400));
          }
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }();
  _animeCoverInFlight[key] = future;
  unawaited(future.whenComplete(() => _animeCoverInFlight.remove(key)));
  return future;
}

/// id -> (横图, 竖图) 注册表：跨分组/缓存合并真实横竖封面。
final _animeCoverRegistry = <String, (String, String)>{};

void _registerAnimeCovers(_AnimeVideo v) {
  final cur = _animeCoverRegistry[v.id] ?? ('', '');
  var land = cur.$1, port = cur.$2;
  for (final u in [v.cover, v.coverPortrait]) {
    if (u.isEmpty) continue;
    if (_isAnimeLandscapeUrl(u)) land = u;
    if (_isAnimePortraitUrl(u)) port = u;
  }
  _animeCoverRegistry[v.id] = (land, port);
}

/// 横图补齐：genre 列表只给竖图（cover/），横图在详情页
/// `thumbnail/<id>l.jpg`（实测 640x360，secure 签名绑定路径）。
/// 横屏模式缺横图时后台拉详情页取真实横图注册，限并发 4、
/// 每 id 只拉一次；取不到才回退竖图裁剪。
final _animeLandscapeDone = <String>{};
final _animeLandscapeQueue = <(String, void Function(), bool)>[];
int _animeLandscapeRunning = 0;

void _ensureAnimeLandscape(
  String id, [
  void Function()? onDone,
  bool priority = false,
]) {
  if ((_animeCoverRegistry[id]?.$1 ?? '').isNotEmpty ||
      _animeLandscapeDone.contains(id)) {
    return;
  }
  if (id.isNotEmpty) {
    // 可见卡优先插队，预加载补取排后面，不堵首屏横图。
    final entry = (id, onDone ?? () {}, priority);
    if (priority) {
      final at = _animeLandscapeQueue.indexWhere((e) => !e.$3);
      _animeLandscapeQueue.insert(
        at < 0 ? _animeLandscapeQueue.length : at,
        entry,
      );
    } else {
      _animeLandscapeQueue.add(entry);
    }
  }
  while (_animeLandscapeRunning < 4 && _animeLandscapeQueue.isNotEmpty) {
    final (vid, cb, _) = _animeLandscapeQueue.removeAt(0);
    if (_animeLandscapeDone.contains(vid)) continue;
    _animeLandscapeDone.add(vid);
    _animeLandscapeRunning++;
    unawaited(() async {
      try {
        final html = await _fetchAnimeHtml('/watch?v=$vid');
        final m = RegExp(
          'https?://[^" ]+/image/thumbnail/${RegExp.escape(vid)}[lh]\\.jpg[^" ]*',
        ).firstMatch(html);
        if (m != null) {
          final cur = _animeCoverRegistry[vid] ?? ('', '');
          _animeCoverRegistry[vid] = (
            _rewriteAnimeCdnHost(m.group(0)!),
            cur.$2,
          );
          _warmAnimeCovers([_animeCoverRegistry[vid]!.$1]);
        }
      } catch (_) {
        _animeLandscapeDone.remove(vid);
      } finally {
        _animeLandscapeRunning--;
        cb();
        _ensureAnimeLandscape('');
      }
    }());
  }
}

extension on _AnimeVideo {
  /// 横屏模式选横图、竖屏模式选竖图；缺对应图回退另一张裁剪。
  String coverFor(bool landscape) {
    _registerAnimeCovers(this);
    final reg = _animeCoverRegistry[id] ?? ('', '');
    if (landscape) {
      if (reg.$1.isNotEmpty) return reg.$1;
      return cover.isNotEmpty ? cover : coverPortrait;
    }
    if (reg.$2.isNotEmpty) return reg.$2;
    return coverPortrait.isNotEmpty ? coverPortrait : cover;
  }
}

/// 封面链接刷新：secure 令牌约 25 天过期，历史/收藏/缓存目录
/// 里的旧链接过期后必 403（云端实测），重试同一链接永远失败。
/// 失败时拉详情页取新签名横/竖封面注册，同 id 并发只拉一次。
final _animeCoverRefreshInFlight = <String, Future<void>>{};

Future<void> _refreshAnimeCovers(String id) {
  if (id.isEmpty) return Future.value();
  final flying = _animeCoverRefreshInFlight[id];
  if (flying != null) return flying;
  final future = () async {
    try {
      final html = await _fetchAnimeHtmlFast('/watch?v=$id');
      final cur = _animeCoverRegistry[id] ?? ('', '');
      var land = cur.$1, port = cur.$2;
      for (final m in RegExp(
        'https?://[^" ]+/image/(?:cover|thumbnail)/'
        '${RegExp.escape(id)}'
        r'[a-z]?\.jpg[^" ]*',
      ).allMatches(html)) {
        final u = _rewriteAnimeCdnHost(m.group(0)!);
        if (_isAnimeLandscapeUrl(u)) land = u;
        if (_isAnimePortraitUrl(u)) port = u;
      }
      _animeCoverRegistry[id] = (land, port);
    } catch (_) {}
  }();
  _animeCoverRefreshInFlight[id] = future;
  unawaited(future.whenComplete(() => _animeCoverRefreshInFlight.remove(id)));
  return future;
}

/// 动漫封面图：内存/磁盘字节缓存命中直接出图（滑回来不重下），
/// 主图失败延迟重试一次，再回退另一张（横↔竖），不空白不闪白。
class _AnimeCoverImage extends StatefulWidget {
  const _AnimeCoverImage(
    this.video, {
    required this.landscape,
    this.cacheWidth = 400,
  });
  final _AnimeVideo video;
  final bool landscape;
  final int cacheWidth;
  @override
  State<_AnimeCoverImage> createState() => _AnimeCoverImageState();
}

class _AnimeCoverImageState extends State<_AnimeCoverImage> {
  Uint8List? _bytes;
  File? _file;
  String _url = '';
  bool _useFallback = false;
  bool _retried = false;
  bool _refreshed = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    if (widget.landscape) {
      _ensureAnimeLandscape(widget.video.id, () {
        if (mounted) setState(() {});
      }, true);
    }
  }

  @override
  void didUpdateWidget(_AnimeCoverImage old) {
    super.didUpdateWidget(old);
    // 列表回收复用同一 State 显示另一部时必须重置，否则上一部的
    // 回退/已重试标记带过来，这部偶尔直接空白不再重试。
    if (old.video.id != widget.video.id || old.landscape != widget.landscape) {
      _bytes = null;
      _file = null;
      _url = '';
      _useFallback = false;
      _retried = false;
      _refreshed = false;
      _failed = false;
    }
  }

  void _fetch(String url) {
    _url = url;
    // 内存命中同步出图：滑回来/切回来不闪占位、不重下。
    final hit = _animeCoverMemoryHit(url);
    if (hit != null) {
      _bytes = hit;
      _file = null;
      return;
    }
    final disk = _animeCoverFileSync(url);
    if (disk != null) {
      _file = disk;
      _bytes = null;
      return;
    }
    unawaited(() async {
      var bytes = await _loadAnimeCoverBytes(url);
      if (!mounted || _url != url) return;
      if (bytes == null && !_retried) {
        // 失败延迟重试一次（不逐出正常缓存），再回退另一张。
        _retried = true;
        await Future<void>.delayed(const Duration(seconds: 1));
        if (!mounted || _url != url) return;
        bytes = await _loadAnimeCoverBytes(url);
        if (!mounted || _url != url) return;
      }
      if (bytes != null) {
        setState(() => _bytes = bytes);
      } else if (!_refreshed) {
        // 旧链接令牌过期是主因：拉详情页换新签名链接再显示，
        // 注册表更新后 build 会用新链接重新 _fetch。
        _refreshed = true;
        await _refreshAnimeCovers(widget.video.id);
        if (!mounted) return;
        final fresh = widget.video.coverFor(widget.landscape);
        if (fresh.isNotEmpty && fresh != url) {
          _retried = false;
          setState(() {});
          return;
        }
        if (!_useFallback) {
          setState(() {
            _useFallback = true;
            _retried = false;
          });
        } else {
          setState(() => _failed = true);
        }
      } else if (!_useFallback) {
        setState(() {
          _useFallback = true;
          _retried = false;
        });
      } else {
        setState(() => _failed = true);
      }
    }());
  }

  @override
  Widget build(BuildContext context) {
    final primary = widget.video.coverFor(widget.landscape);
    final fallback = widget.video.coverFor(!widget.landscape);
    final url = _useFallback && fallback != primary ? fallback : primary;
    if (url.isEmpty) {
      return ColoredBox(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: const Center(child: Icon(Icons.animation_rounded)),
      );
    }
    if (url != _url) _fetch(url);
    final bytes = _bytes;
    if (bytes == null && _file != null) {
      return Image.file(
        _file!,
        fit: BoxFit.cover,
        cacheWidth: widget.cacheWidth,
        gaplessPlayback: true,
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) => ColoredBox(
          color: Theme.of(context).colorScheme.surfaceContainerLow,
          child: const Center(child: Icon(Icons.animation_rounded)),
        ),
      );
    }
    if (bytes == null) {
      return ColoredBox(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: Center(
          child: _failed
              ? const Icon(Icons.animation_rounded)
              : const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
        ),
      );
    }
    // 同一 Uint8List 实例 + 同 cacheWidth = 解码缓存命中；
    // gaplessPlayback 换图（横图补齐/回退）不闪占位。
    return Image.memory(
      bytes,
      fit: BoxFit.cover,
      cacheWidth: widget.cacheWidth,
      gaplessPlayback: true,
      excludeFromSemantics: true,
      errorBuilder: (_, _, _) => ColoredBox(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: const Center(child: Icon(Icons.animation_rounded)),
      ),
    );
  }
}

// 播放/数据主源优先 hanime123.one/enter 直连；失败/超时 6 秒
// 依次切同源备用（Han1meViewer 域名池）：hanime1.me、hanimeone.me
// （实测同结构可达）、hanime1.com、javchu.com（同源 AV 站，最后）。
const _animeBases = [
  'https://www.hanime123.one',
  'https://hanime1.me',
  'https://hanimeone.me',
  'https://hanime1.com',
  'https://javchu.com',
];

const _animeGroups = <(String, String)>[
  ('最新里番', '/search?genre=%E8%A3%8F%E7%95%AA'),
  ('最新上市', '/search?sort=%E6%9C%80%E6%96%B0%E4%B8%8A%E5%B8%82'),
  ('最新上传', '/search?sort=%E6%9C%80%E6%96%B0%E4%B8%8A%E5%82%B3'),
  ('他们在看', '/search?sort=%E4%BB%96%E5%80%91%E5%9C%A8%E7%9C%8B'),
  (
    '泡面番',
    '/search?genre=%E6%B3%A1%E9%BA%B5%E7%95%AA&sort=%E6%9C%80%E6%96%B0%E4%B8%8A%E5%82%B3',
  ),
  (
    '动态动画',
    '/search?genre=Motion%20Anime&sort=%E6%9C%80%E6%96%B0%E4%B8%8A%E5%82%B3',
  ),
  ('3D作品', '/search?genre=3DCG&sort=%E6%9C%80%E6%96%B0%E4%B8%8A%E5%82%B3'),
  ('2.5D', '/search?genre=2.5D&sort=%E6%9C%80%E6%96%B0%E4%B8%8A%E5%82%B3'),
  (
    '2D动画',
    '/search?genre=2D%E5%8B%95%E7%95%AB&sort=%E6%9C%80%E6%96%B0%E4%B8%8A%E5%82%B3',
  ),
  (
    'AI生成',
    '/search?genre=AI%E7%94%9F%E6%88%90&sort=%E6%9C%80%E6%96%B0%E4%B8%8A%E5%82%B3',
  ),
  ('MMD', '/search?genre=MMD&sort=%E6%9C%80%E6%96%B0%E4%B8%8A%E5%82%B3'),
];

List<_AnimeVideo> _parseAnimeCards(String html) {
  final out = <_AnimeVideo>[];
  final seen = <String>{};
  final linkRe = RegExp(
    r'href="(?:https?://[^"/]+)?(/watch\?v=([A-Za-z0-9_-]+)[^"]*)"',
  );
  final matches = linkRe.allMatches(html).toList();
  for (var i = 0; i < matches.length; i++) {
    final m = matches[i];
    final id = m.group(2)!;
    if (!seen.add(id)) continue;
    final end = i + 1 < matches.length ? matches[i + 1].start : html.length;
    final seg = html.substring(m.start, end.clamp(m.start, m.start + 1600));
    final imgs = RegExp(r'<img[^>]+(?:data-src|src)="([^"]+)"')
        .allMatches(seg)
        .map((e) => e.group(1)!)
        .where((u) => !u.contains('avatar'))
        .toList();
    if (imgs.isEmpty) continue;
    // 只存 HTML 里真实出现的封面：cover/ 为竖图、thumbnail/ 为横图，
    // 绝不按后缀推导（secure 令牌绑定路径，推导地址必 403 破图）。
    // 相对地址按实际抓取域名补全在 _fetchAnimeCards 层处理不了，
    // 这里相对地址以 hanime123 直连域名补全（播放/数据主源）。
    String abs(String u) =>
        u.startsWith('http') ? u : 'https://www.hanime123.one$u';
    final portraitImg = imgs.where(_isAnimePortraitUrl).firstOrNull;
    final landscapeImg = imgs.where(_isAnimeLandscapeUrl).firstOrNull;
    final img = landscapeImg ?? portraitImg ?? imgs.first;
    final coverPortrait = portraitImg != null
        ? _sanitizeAnimeCover(abs(portraitImg))
        : '';
    var title =
        RegExp(
          r'class="[^"]*title[^"]*"[^>]*>([^<]+)<',
        ).firstMatch(seg)?.group(1) ??
        RegExp(r'alt="([^"]+)"').firstMatch(seg)?.group(1) ??
        RegExp(r'title="([^"]+)"').firstMatch(seg)?.group(1) ??
        '';
    title = _unescape(title.replaceAll(RegExp(r'<[^>]+>'), ''));
    if (title.isEmpty) continue;
    final meta =
        RegExp(
          r'class="[^"]*(?:meta|author|views)[^"]*"[^>]*>([^<]+)<',
        ).firstMatch(seg)?.group(1) ??
        '';
    String pick(String cls) => _unescape(
      RegExp('class="$cls"[^>]*>([\\s\\S]*?)<').firstMatch(seg)?.group(1) ?? '',
    ).trim();
    final stats = RegExp(
      r'class="stat-item"[^>]*>([\s\S]*?)</div>',
    ).allMatches(seg).map((e) => _unescape(e.group(1)!).trim()).toList();
    out.add(
      _AnimeVideo(
        id,
        title,
        _sanitizeAnimeCover(abs(img)),
        _unescape(meta),
        duration: pick('duration'),
        views: stats.where((e) => e.contains('次')).firstOrNull ?? '',
        artist: _unescape(
          RegExp(
                r'class="subtitle"[^>]*>[\s\S]*?<a[^>]*>([^<]+)<',
              ).firstMatch(seg)?.group(1) ??
              '',
        ).trim(),
        uploadTime: pick('subtitle-time').replaceAll('•', '').trim(),
        coverPortrait: coverPortrait,
      ),
    );
  }
  return out;
}

/// 动漫主源 hanime123.one/enter 直连优先；失败/6 秒超时依次切
/// 同源备用 hanime1.me→hanimeone.me→hanime1.com→javchu.com，
/// 全部失败才报错可重试。详情/播放/列表共用此顺序。
Future<String> _fetchAnimeHtml(String path) async {
  Object? last;
  for (var i = 0; i < _animeBases.length; i++) {
    try {
      return await _fetchHtml(
        '${_animeBases[i]}$path',
        referer: 'https://www.hanime123.one/enter',
        module: 'anime',
      ).timeout(const Duration(seconds: 6));
    } catch (e) {
      last = e;
    }
  }
  throw last ?? StateError('load failed');
}

/// 详情提速：主源先行，1.2 秒未回就并行竞速备用源，先到先用。
/// 此前逐站串行、每站等满 6 秒超时，主源慢时详情特别慢。
Future<String> _fetchAnimeHtmlFast(String path) async =>
    (await _fetchAnimeHtmlFastBase(path)).$2;

/// 同上竞速，并返回实际命中的站点（播放 Referer 要对准该站）。
Future<(String, String)> _fetchAnimeHtmlFastBase(String path) async {
  final completer = Completer<(String, String)>();
  var pending = 0;
  Object? last;
  void launch(int i) {
    if (i >= _animeBases.length || completer.isCompleted) return;
    pending++;
    _fetchHtml(
          '${_animeBases[i]}$path',
          referer: 'https://www.hanime123.one/enter',
          module: 'anime',
        )
        .timeout(const Duration(seconds: 6))
        .then((html) {
          if (!completer.isCompleted) {
            completer.complete((_animeBases[i], html));
          }
        })
        .catchError((Object e) {
          last = e;
          pending--;
          if (pending == 0 && !completer.isCompleted) {
            // 全部已启动且都失败：继续启动下一备用源，没有才报错。
            if (i + 1 < _animeBases.length) {
              launch(i + 1);
            } else {
              completer.completeError(last ?? StateError('load failed'));
            }
          }
        });
  }

  launch(0);
  // 主源 1.2 秒未回，并行竞速第二源；再 1.5 秒未回竞速第三源。
  Timer(const Duration(milliseconds: 1200), () => launch(1));
  Timer(const Duration(milliseconds: 2700), () => launch(2));
  return completer.future;
}

Future<List<_AnimeVideo>> _fetchAnimeCards(String path) async {
  final items = _parseAnimeCards(await _fetchAnimeHtml(path));
  for (final v in items) {
    _registerAnimeCovers(v);
  }
  if (items.isEmpty) throw StateError('empty');
  return items;
}

List<(String, List<_AnimeVideo>)> _animeCachedGroups = [];
final _animeSearchCache = <String, List<_AnimeVideo>>{};
Future<void>? _animePreloadFuture;

void _persistAnimeGroups(LocalStore store) {
  unawaited(
    store.preferences.setString(
      'anime_groups_cache_v3',
      jsonEncode({
        for (final g in _animeCachedGroups)
          g.$1: [for (final v in g.$2) v.toJson()],
      }),
    ),
  );
}

void _restoreAnimeGroups(LocalStore store) {
  if (_animeCachedGroups.isNotEmpty) return;
  try {
    final raw = store.preferences.getString('anime_groups_cache_v3');
    if (raw == null || raw.isEmpty) return;
    final map = jsonDecode(raw) as Map<String, dynamic>;
    _animeCachedGroups = [
      for (final g in _animeGroups)
        if (map[g.$1] is List && (map[g.$1] as List).isNotEmpty)
          (
            g.$1,
            [
              for (final v in map[g.$1] as List)
                _AnimeVideo.fromJson(v as Map<String, dynamic>),
            ],
          ),
    ];
  } catch (_) {}
}

/// 启动后台预加载动漫分组（与漫画同标准）：恢复持久缓存秒开，
/// 再后台逐组刷新，哪组先到先更新缓存，不等齐。
/// 分区页缓存：每分区前两页整页持久化，点「更多」直接显示不转圈。
final _animeGroupPages = <String, List<_AnimeVideo>>{};

void _persistAnimeGroupPages(LocalStore store) {
  unawaited(
    store.preferences.setString(
      'anime_group_pages_cache_v3',
      jsonEncode({
        for (final e in _animeGroupPages.entries)
          e.key: [for (final v in e.value) v.toJson()],
      }),
    ),
  );
}

void _restoreAnimeGroupPages(LocalStore store) {
  if (_animeGroupPages.isNotEmpty) return;
  try {
    final raw = store.preferences.getString('anime_group_pages_cache_v3');
    if (raw == null || raw.isEmpty) return;
    final map = jsonDecode(raw) as Map<String, dynamic>;
    map.forEach((k, v) {
      if (v is List && v.isNotEmpty) {
        _animeGroupPages[k] = [
          for (final e in v) _AnimeVideo.fromJson(e as Map<String, dynamic>),
        ];
      }
    });
  } catch (_) {}
}

String _animePagePath(String path, int page) =>
    page <= 1 ? path : '$path&page=$page';

/// 合并一页进分区缓存：已有更长缓存不被刷新冲掉（同漫画标准）。
void _mergeAnimeGroupPage(
  LocalStore store,
  String title,
  List<_AnimeVideo> items, {
  required bool replace,
}) {
  final old = _animeGroupPages[title] ?? const <_AnimeVideo>[];
  if (replace && old.length > items.length) return;
  final seen = <String>{};
  _animeGroupPages[title] = [
    for (final v in [...(replace ? items : old), ...(replace ? old : items)])
      if (seen.add(v.id)) v,
  ];
  _persistAnimeGroupPages(store);
}

/// 动漫封面提前加载：启动预加载阶段把封面字节下进磁盘+内存
/// 缓存（_loadAnimeCoverBytes，与显示组件同一缓存键），切进
/// 动漫直接命中即时显示。2.0.91 修：此前预热进 Flutter 解码
/// 缓存（200 张/64MB 与短剧漫画共用）很快被挤出且无磁盘层，
/// 并发只有 2、队列封顶 160、横竖两套一起热、去重在出队时
/// 就移除导致重复排队——预热基本白费。现：字节落盘不怕挤出，
/// 并发 8、队列封顶 900、按规范键永久去重（下过不再排），
/// 当前封面方向优先、另一方向随后。
final _animeCoverWarmQueue = <String>[];
final _animeCoverWarmQueued = <String>{};
int _animeCoverWarmRunning = 0;

void _warmAnimeCovers(
  Iterable<String> urls, {
  int cacheWidth = 400,
  bool priority = false,
}) {
  var at = 0;
  for (final u in urls) {
    if (u.isEmpty || _animeCoverWarmQueue.length >= 600) continue;
    final key = _animeCoverKey(u);
    if (_animeCoverBytesCache.containsKey(key) ||
        _animeCoverDiskIndex.contains('${md5.convert(utf8.encode(key))}.img') ||
        _animeCoverInFlight.containsKey(key) ||
        !_animeCoverWarmQueued.add(key)) {
      continue;
    }
    // 轮播抽中封面插队优先热，其余按排队顺序。
    if (priority) {
      _animeCoverWarmQueue.insert(at++, u);
    } else {
      _animeCoverWarmQueue.add(u);
    }
  }
  // 同漫画预热：滚动中暂停开新任务，停下自动续泵。
  if (ScrollPauseGate.isScrolling) {
    ScrollPauseGate.runWhenIdle(
      _warmAnimeCovers,
      () => _warmAnimeCovers(const []),
    );
    return;
  }
  while (_animeCoverWarmRunning < 2 && _animeCoverWarmQueue.isNotEmpty) {
    final url = _animeCoverWarmQueue.removeAt(0);
    _animeCoverWarmRunning++;
    unawaited(
      _loadAnimeCoverBytes(url).whenComplete(() {
        _animeCoverWarmRunning--;
        _warmAnimeCovers(const []);
      }),
    );
  }
}

/// 一组动漫封面预热：当前方向前 14 张（主页整排+分区页首屏）
/// 先热，另一方向前 8 张随后（切换模式即时换图）。
void _warmAnimeGroupCovers(List<_AnimeVideo> items) {
  final top = items.take(14).toList();
  for (final v in top.take(8)) {
    _ensureAnimeLandscape(v.id);
  }
  final landscape = coverLandscapeFor('anime').value;
  _warmAnimeCovers(top.map((v) => v.coverFor(landscape)));
  _warmAnimeCovers(top.take(8).map((v) => v.coverFor(!landscape)));
}

/// 启动后台预加载动漫 11 分区（与漫画同标准）：恢复持久缓存秒开，
/// 每批 2 个分区不抢带宽，逐组刷新主页排 + 预拉分区页第二页。
Future<void> preloadAnimeSection(LocalStore store) {
  _restoreAnimeGroups(store);
  _restoreAnimeGroupPages(store);
  // 进软件就提前加载封面：先用持久缓存的分组/分区页封面预热，
  // 不等网络刷新回来。轮播每次随机抽 6 部，候选池「他们在看」
  // 整组（已加载全部）横图按轮播尺寸 800 优先预热，抽中哪 6 张
  // 都直接命中；11 组封面随后按卡片尺寸预热。
  final watching = _animeCachedGroups
      .where((g) => g.$1 == '他们在看')
      .expand((g) => g.$2)
      .toList();
  _warmAnimeCovers(watching.map((v) => v.coverFor(true)), cacheWidth: 800);
  // 第一遍只热每组当前方向前 4 张（下滑每组首屏），
  // 第二遍补齐整排+另一方向，首屏封面不被后面的挤占带宽。
  final landscape = coverLandscapeFor('anime').value;
  for (final g in _animeCachedGroups) {
    _warmAnimeCovers(g.$2.take(4).map((v) => v.coverFor(landscape)));
  }
  for (final g in _animeCachedGroups) {
    _warmAnimeGroupCovers(g.$2);
  }
  for (final items in _animeGroupPages.values) {
    _warmAnimeGroupCovers(items);
  }
  return _animePreloadFuture ??= () async {
    try {
      for (var i = 0; i < _animeGroups.length; i += 2) {
        await Future.wait([
          for (final g in _animeGroups.skip(i).take(2))
            _fetchAnimeCards(g.$2)
                .then((items) async {
                  final next = items.take(14).toList();
                  final at = _animeCachedGroups.indexWhere((e) => e.$1 == g.$1);
                  if (at >= 0) {
                    _animeCachedGroups[at] = (g.$1, next);
                  } else {
                    final order = _animeGroups.indexWhere((e) => e.$1 == g.$1);
                    var pos = _animeCachedGroups.length;
                    for (var j = 0; j < _animeCachedGroups.length; j++) {
                      if (_animeGroups.indexWhere(
                            (e) => e.$1 == _animeCachedGroups[j].$1,
                          ) >
                          order) {
                        pos = j;
                        break;
                      }
                    }
                    _animeCachedGroups.insert(pos, (g.$1, next));
                  }
                  _persistAnimeGroups(store);
                  _mergeAnimeGroupPage(store, g.$1, items, replace: true);
                  // 新数据封面立刻预热（主页+分区页第一页）。
                  _warmAnimeGroupCovers(items);
                  if (g.$1 == '他们在看') {
                    _warmAnimeCovers(
                      items.map((v) => v.coverFor(true)),
                      cacheWidth: 800,
                    );
                  }
                  // 第二页预拉，点进分区往下滑直接接上。
                  try {
                    final page2 = await _fetchAnimeCards(
                      _animePagePath(g.$2, 2),
                    );
                    _mergeAnimeGroupPage(store, g.$1, page2, replace: false);
                    // 分区页第二页封面同样预热，往下滑直接显示。
                    _warmAnimeGroupCovers(page2);
                  } catch (_) {}
                })
                .catchError((_) {}),
        ]);
      }
    } finally {
      _animePreloadFuture = null;
    }
  }();
}

/// Han1meViewer 手机端卡宽公式（rememberCardResponsiveWidth +
/// HorizontalCardCountConfig 默认值）：屏宽 <350 显示 1.5 张、
/// <600 显示 2.1 张、<840 显示 4.1 张、否则 5.1 张；
/// 卡宽=(屏宽-16*2-8*(张数-1))/张数。393dp 屏约 168dp，
/// 不是 2.0.87 误取的 116。网格最小卡宽 145dp，手机 2 列。
double _animeCardWidth(BuildContext context, [bool landscape = true]) {
  final w = MediaQuery.sizeOf(context).width;
  // 横卡照 Han1meViewer：一排 2.1 张（393dp 屏约 168）。
  // 竖卡用户反馈太大（2.0.91 改小）：一排 3.1 张（393dp 屏
  // 约 111，为横卡约 0.66 倍），行高随竖封面 3:4 同步降低。
  final count = landscape
      ? (w < 350
            ? 1.5
            : w < 600
            ? 2.1
            : w < 840
            ? 4.1
            : 5.1)
      : (w < 350
            ? 2.2
            : w < 600
            ? 3.1
            : w < 840
            ? 5.1
            : 6.1);
  return (w - 32 - 8 * (count - 1)) / count;
}

int _animeGridColumns(BuildContext context, [bool landscape = true]) {
  final w = MediaQuery.sizeOf(context).width;
  // 竖屏网格手机 3 列（最小卡宽约 110），横屏照 Han1me 145/2 列。
  final minW = landscape ? 145 : 110;
  final cols = ((w - 16 + 8) / (minW + 8)).floor();
  final floor = landscape ? 2 : 3;
  return cols < floor ? floor : (cols > 8 ? 8 : cols);
}

double _animeCardHeight(double width, bool landscape) =>
    width * (landscape ? 9 / 16 : 4 / 3) + 63;

SliverGridDelegate _animeGridDelegate(BuildContext context, bool landscape) {
  final cols = _animeGridColumns(context, landscape);
  final w = MediaQuery.sizeOf(context).width;
  final cardW = (w - 16 - 8 * (cols - 1)) / cols;
  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: cols,
    mainAxisSpacing: 8,
    crossAxisSpacing: 8,
    childAspectRatio: cardW / _animeCardHeight(cardW, landscape),
  );
}

class _AnimeSection extends StatefulWidget {
  const _AnimeSection({
    required this.store,
    this.onBackExit,
    this.subTab = 0,
    this.onSubTabChanged,
  });
  final LocalStore store;
  final VoidCallback? onBackExit;
  final int subTab; // 0 发现 1 收藏（共用底栏控制）
  final ValueChanged<int>? onSubTabChanged;
  @override
  State<_AnimeSection> createState() => _AnimeSectionState();
}

class _AnimeSectionState extends State<_AnimeSection> {
  final _search = TextEditingController();
  final _carousel = PageController();
  int _carouselIndex = 0;
  int _carouselDir = 1; // 自动播放来回方向：1 正向、-1 反向
  Timer? _carouselTimer;
  bool _carouselHold = false;
  bool _carouselVisible = true;
  DateTime? _carouselResumeAt;
  bool? _sectionActive;
  // 轮播随机抽结果：本次停留期间稳定，离开再进/下拉刷新重抽。
  List<_AnimeVideo> _banner = [];
  bool _bannerDrawn = false;
  bool _loading = true;
  String? _error;
  String _query = '';
  List<(String, List<_AnimeVideo>)> _groups = [];
  List<_AnimeVideo> _results = [];
  int _loadGen = 0; // 旧请求结果不许串到新搜索/刷新
  bool _searchFailed = false;

  List<_AnimeVideo> get _favorites {
    final raw = widget.store.preferences.getString('anime_shelf');
    if (raw == null || raw.isEmpty) return [];
    try {
      return (jsonDecode(raw) as List)
          .map((e) => _AnimeVideo.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return [];
    }
  }

  @override
  void initState() {
    super.initState();
    _restoreAnimeGroups(widget.store);
    _restoreAnimeGroupPages(widget.store);
    _loadAnimeDetailDiskCache(widget.store);
    if (_animeCachedGroups.isNotEmpty) {
      // 冷启动/重复进入：持久缓存直接显示，后台刷新不转圈。
      _groups = _animeCachedGroups;
      _loading = false;
    }
    _maybeDrawBanner();
    // 进了动漫才加载全部组+封面（开机不预加载，不偷跑流量）。
    unawaited(preloadAnimeSection(widget.store));
    unawaited(_load());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 分区页常驻不销毁：靠 SectionScope 判断离开/重新进入动漫。
    final active = (SectionScope.of(context)?.current ?? 2) == 2;
    final was = _sectionActive;
    _sectionActive = active;
    if (was == false && active) {
      // 重新进入动漫：轮播重新随机抽，自动播放恢复。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _drawBanner();
        _scheduleCarousel();
      });
    }
  }

  @override
  void dispose() {
    _carouselTimer?.cancel();
    _search.dispose();
    _carousel.dispose();
    super.dispose();
  }

  /// 轮播只放近 5 年内作品：相对时间（x年前/個月前/週前/天前）
  /// 与绝对日期都换算；解析不出保守排除，不拿旧作凑数。
  bool _within5Years(String t) {
    t = _unescape(t).trim();
    if (t.isEmpty) return false;
    final abs = RegExp(r'(\d{4})[-/年](\d{1,2})?[-/月]?(\d{1,2})?').firstMatch(t);
    if (abs != null && t.contains(RegExp(r'\d{4}[-/年]'))) {
      final date = DateTime(
        int.parse(abs.group(1)!),
        int.tryParse(abs.group(2) ?? '') ?? 1,
        int.tryParse(abs.group(3) ?? '') ?? 1,
      );
      final now = DateTime.now();
      return !date.isBefore(DateTime(now.year - 5, now.month, now.day));
    }
    final m = RegExp(
      r'(\d+(?:\.\d+)?)\s*(年|個月|个月|月|週|周|天|日|小時|小时|分鐘|分钟|秒)前',
    ).firstMatch(t);
    if (m == null) return false;
    final n = double.parse(m.group(1)!);
    return switch (m.group(2)) {
      '年' => n <= 5,
      '個月' || '个月' || '月' => n <= 60,
      '週' || '周' => n <= 261,
      '天' || '日' => n <= 1826,
      _ => true,
    };
  }

  bool _hasLandscape(_AnimeVideo v) =>
      _isAnimeLandscapeUrl(v.cover) ||
      _isAnimeLandscapeUrl(v.coverPortrait) ||
      (_animeCoverRegistry[v.id]?.$1 ?? '').isNotEmpty;

  /// 随机抽轮播 6 部：候选池优先「他们在看」整组已加载全部，
  /// 只含近 5 年内作品（5 年外/时间不明排除），不足从其他分组
  /// 近 5 年补，仍不足少于 6 张也不拿旧作凑；横图优先；不重复。
  void _drawBanner() {
    final seen = <String>{};
    List<_AnimeVideo> poolOf(Iterable<_AnimeVideo> items) {
      final pool = [
        for (final v in items)
          if (seen.add(v.id) && _within5Years(v.uploadTime)) v,
      ]..shuffle(math.Random());
      // 洗牌后横图在前（保持随机序），轮播横图优先。
      return [
        ...pool.where(_hasLandscape),
        ...pool.where((v) => !_hasLandscape(v)),
      ];
    }

    final watching = poolOf([
      ..._groups.where((g) => g.$1 == '他们在看').expand((g) => g.$2),
      ...?_animeGroupPages['他们在看'],
    ]);
    var picked = watching.take(6).toList();
    if (picked.length < 6) {
      final rest = poolOf(
        _groups.where((g) => g.$1 != '他们在看').expand((g) => g.$2),
      );
      picked = [...picked, ...rest.take(6 - picked.length)];
    }
    if (picked.isEmpty) return;
    _banner = picked;
    _bannerDrawn = true;
    _carouselIndex = 0;
    _carouselDir = 1;
    // 抽中封面立即优先预热同一缓存（同键、轮播尺寸 800）。
    _warmAnimeCovers(
      picked.map((v) => v.coverFor(true)),
      cacheWidth: 800,
      priority: true,
    );
    for (final v in picked) {
      _ensureAnimeLandscape(v.id, () {
        _warmAnimeCovers([v.coverFor(true)], cacheWidth: 800, priority: true);
        if (mounted) setState(() {});
      }, true);
    }
    if (_carousel.hasClients) _carousel.jumpToPage(0);
    if (mounted) setState(() {});
    _scheduleCarousel();
  }

  /// 首次有「他们在看」数据才抽（不等最慢组）；加载完仍没有
  /// 该组时用其他分组补抽。抽过后本次停留不再重抽。
  void _maybeDrawBanner({bool loadFinished = false}) {
    if (_bannerDrawn || _groups.isEmpty) return;
    final hasWatching = _groups.any((g) => g.$1 == '他们在看' && g.$2.isNotEmpty);
    if (hasWatching || loadFinished) _drawBanner();
  }

  Future<void> _refreshDiscover() async {
    await _load();
    // 下拉刷新后重新随机抽轮播。
    if (mounted && _query.isEmpty) _drawBanner();
  }

  /// 轮播自动播放：每张停留 5 秒，450ms 滑下一张，末张反向
  /// 往回、首张再正向（ping-pong，不跳切回开头）。
  void _scheduleCarousel() {
    _carouselTimer?.cancel();
    if (!mounted || _banner.length < 2) return;
    _carouselTimer = Timer(const Duration(seconds: 5), _advanceCarousel);
  }

  void _advanceCarousel() {
    if (!mounted || _banner.length < 2) return;
    final resumeAt = _carouselResumeAt;
    final blocked =
        _carouselHold ||
        !_carouselVisible ||
        _sectionActive == false ||
        widget.subTab != 0 ||
        _query.isNotEmpty ||
        !(ModalRoute.of(context)?.isCurrent ?? true) ||
        (resumeAt != null && DateTime.now().isBefore(resumeAt));
    if (blocked) {
      // 手指按住/滑出可见区/切分区/进详情时暂停，1 秒后复查恢复。
      _carouselTimer = Timer(const Duration(seconds: 1), _advanceCarousel);
      return;
    }
    var next = _carouselIndex + _carouselDir;
    if (next >= _banner.length) {
      _carouselDir = -1;
      next = _banner.length - 2;
    } else if (next < 0) {
      _carouselDir = 1;
      next = 1;
    }
    if (_carousel.hasClients) {
      unawaited(
        _carousel.animateToPage(
          next,
          duration: const Duration(milliseconds: 450),
          curve: Curves.easeInOut,
        ),
      );
    }
    _scheduleCarousel();
  }

  Future<void> _load() async {
    final gen = ++_loadGen;
    final query = _query;
    // 刷新保留已加载内容显示，后台拉新替换，不整页转圈重载。
    setState(() {
      _loading = _groups.isEmpty && _results.isEmpty;
      _error = null;
      _searchFailed = false;
    });
    try {
      if (query.isNotEmpty) {
        final cached = _animeSearchCache[query];
        if (cached != null && _results.isEmpty) {
          setState(() {
            _results = cached;
            _loading = false;
          });
        }
        final items = await _fetchAnimeCards(
          '/search?query=${Uri.encodeQueryComponent(query)}',
        );
        if (!mounted || gen != _loadGen) return;
        _animeSearchCache[query] = items;
        _warmAnimeGroupCovers(items);
        setState(() {
          _results = items;
          _loading = false;
        });
        return;
      }
      // 逐组填入：哪组先到先显示，不等最慢一组拖住整页；
      // 刷新时旧分组保留，新数据同名替换，顺序固定不跳。
      var anyOk = false;
      await Future.wait([
        for (final g in _animeGroups)
          _fetchAnimeCards(g.$2)
              .then((items) {
                anyOk = true;
                if (!mounted || gen != _loadGen) return;
                final next = items.take(14).toList();
                setState(() {
                  final merged = [..._groups];
                  final i = merged.indexWhere((e) => e.$1 == g.$1);
                  if (i >= 0) {
                    merged[i] = (g.$1, next);
                  } else {
                    final order = _animeGroups.indexWhere((e) => e.$1 == g.$1);
                    var at = merged.length;
                    for (var j = 0; j < merged.length; j++) {
                      if (_animeGroups.indexWhere((e) => e.$1 == merged[j].$1) >
                          order) {
                        at = j;
                        break;
                      }
                    }
                    merged.insert(at, (g.$1, next));
                  }
                  _groups = merged;
                  _loading = false;
                });
                _animeCachedGroups = _groups;
                _maybeDrawBanner();
                _warmAnimeGroupCovers(next);
                _persistAnimeGroups(widget.store);
                _mergeAnimeGroupPage(widget.store, g.$1, items, replace: true);
              })
              .catchError((_) {}),
      ]);
      if (!mounted || gen != _loadGen) return;
      if (!anyOk && _groups.isEmpty) throw StateError('empty');
      _maybeDrawBanner(loadFinished: true);
      setState(() => _loading = false);
    } catch (e) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        if (query.isNotEmpty) {
          // 搜索失败：有旧结果保留显示，没有则给空状态重试，不空白。
          _searchFailed = _results.isEmpty;
        } else if (_groups.isEmpty && _results.isEmpty) {
          _error = '$e';
        }
      });
    }
  }

  bool _isAnimeFav(_AnimeVideo video) =>
      _favorites.any((e) => e.id == video.id);

  Future<void> _toggleAnimeFav(_AnimeVideo video) async {
    final favs = _favorites;
    final next = favs.any((e) => e.id == video.id)
        ? favs.where((e) => e.id != video.id).toList()
        : [video, ...favs];
    await widget.store.preferences.setString(
      'anime_shelf',
      jsonEncode(next.map((e) => e.toJson()).toList()),
    );
    if (mounted) setState(() {});
  }

  Future<void> _recordAnimeHistory(_AnimeVideo video) async {
    // 历史存双封面：注册表已有真实横/竖图时补齐，记录页横竖切换都有图。
    _registerAnimeCovers(video);
    final reg = _animeCoverRegistry[video.id] ?? ('', '');
    if ((video.coverPortrait.isEmpty && reg.$2.isNotEmpty) ||
        (!_isAnimeLandscapeUrl(video.cover) && reg.$1.isNotEmpty)) {
      video = _AnimeVideo(
        video.id,
        video.title,
        reg.$1.isNotEmpty ? reg.$1 : video.cover,
        video.meta,
        duration: video.duration,
        views: video.views,
        artist: video.artist,
        uploadTime: video.uploadTime,
        coverPortrait: reg.$2.isNotEmpty ? reg.$2 : video.coverPortrait,
      );
    }
    try {
      final raw = widget.store.preferences.getString('anime_history');
      final hist = raw == null || raw.isEmpty
          ? <_AnimeVideo>[]
          : (jsonDecode(raw) as List)
                .map((e) => _AnimeVideo.fromJson(e as Map<String, dynamic>))
                .where((e) => e.id != video.id)
                .toList();
      await widget.store.preferences.setString(
        'anime_history',
        jsonEncode([video, ...hist].take(60).map((e) => e.toJson()).toList()),
      );
    } catch (_) {}
  }

  /// 点卡片先进详情页（同短剧详情），立即播放/选集才进播放页。
  Future<void> _open(_AnimeVideo video) async {
    // 详情走根导航（同短剧/漫画详情）+ 不透明路由：此前走壳内
    // 嵌套导航，主题转场整页淡入（FadeTransition）叠上详情
    // 半透明渐变背景，主页轮播/分区透出与详情文字重叠乱排。
    // 进入只轻微缩放、全程不透明不透主页；退出保留缩小淡出。
    await Navigator.of(context, rootNavigator: true).push(
      PageRouteBuilder<void>(
        opaque: true,
        // 进入/返回同一速度（用户定）。
        transitionDuration: const Duration(milliseconds: 200),
        reverseTransitionDuration: const Duration(milliseconds: 200),
        pageBuilder: (_, _, _) => RepaintBoundary(
          child: _AnimeDetailPage(
            video: video,
            isFavorite: () => _isAnimeFav(video),
            onToggleFavorite: () => _toggleAnimeFav(video),
            onPlay: (v, changed) =>
                unawaited(_openPlay(v, onEpisodeChanged: changed)),
            onOpenDetail: (v) => unawaited(_open(v)),
            onSearch: _openSearch,
          ),
        ),
        transitionsBuilder: (_, animation, secondary, child) {
          child = TransitionFreeze(
            animation: animation,
            secondaryAnimation: secondary,
            child: child,
          );
          final curved = animation.drive(
            CurveTween(curve: Curves.easeOutCubic),
          );
          return AnimatedBuilder(
            animation: curved,
            builder: (_, child) {
              final reversing =
                  animation.status == AnimationStatus.reverse ||
                  animation.status == AnimationStatus.dismissed;
              return ClipRRect(
                borderRadius: BorderRadius.circular(24),
                clipBehavior: curved.value < 1 ? Clip.hardEdge : Clip.none,
                child: Opacity(
                  // 进入不淡入（不透出主页重叠），退出才淡出。
                  opacity: reversing ? curved.value.clamp(0.0, 1.0) : 1,
                  child: Transform.scale(
                    scale: 0.96 + 0.04 * curved.value,
                    child: child,
                  ),
                ),
              );
            },
            child: child,
          );
        },
      ),
    );
    if (mounted) {
      setState(() {});
      _scheduleCarousel();
    }
  }

  /// 标签/作者点击进搜索页搜该词（照 Han1meViewer 标签/作者
  /// 跳转），返回回详情；结果卡片点开仍进详情。
  void _openSearch(String query) {
    final q = query.trim();
    if (q.isEmpty) return;
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) => _AnimeSearchPage(query: q, cardBuilder: _card),
      ),
    );
  }

  Future<void> _openPlay(
    _AnimeVideo video, {
    void Function(_AnimeVideo)? onEpisodeChanged,
  }) async {
    await _recordAnimeHistory(video);
    if (!mounted) return;
    // 播放页根导航不透明路由，栈：主页→详情→播放，退出只退
    // 播放页回详情。此前零过渡整页硬切不丝滑，用户连按返回时
    // 第二下直接落到详情上把详情也退掉、直达主页。现进入
    // 轻微缩放不淡入（不透详情重叠），退出缩小淡出深到浅
    // （同详情退出/短剧退出），只 Transform/Opacity 可中断。
    await Navigator.of(context, rootNavigator: true).push(
      PageRouteBuilder<void>(
        opaque: true,
        // 进入/返回同一速度（用户定）。
        transitionDuration: const Duration(milliseconds: 200),
        reverseTransitionDuration: const Duration(milliseconds: 200),
        pageBuilder: (_, _, _) => RepaintBoundary(
          child: _AnimePlayPage(
            store: widget.store,
            video: video,
            isFavorite: _isAnimeFav,
            onToggleFavorite: _toggleAnimeFav,
            onEpisodeChanged: (v) {
              unawaited(_recordAnimeHistory(v));
              onEpisodeChanged?.call(v);
            },
          ),
        ),
        transitionsBuilder: (_, animation, secondary, child) {
          child = TransitionFreeze(
            animation: animation,
            secondaryAnimation: secondary,
            child: child,
          );
          final curved = animation.drive(
            CurveTween(curve: Curves.easeOutCubic),
          );
          return AnimatedBuilder(
            animation: curved,
            builder: (_, child) {
              final reversing =
                  animation.status == AnimationStatus.reverse ||
                  animation.status == AnimationStatus.dismissed;
              return ClipRRect(
                borderRadius: BorderRadius.circular(24),
                clipBehavior: curved.value < 1 ? Clip.hardEdge : Clip.none,
                child: Opacity(
                  opacity: reversing ? curved.value.clamp(0.0, 1.0) : 1,
                  child: Transform.scale(
                    scale: 0.96 + 0.04 * curved.value,
                    child: child,
                  ),
                ),
              );
            },
            child: child,
          );
        },
      ),
    );
    if (mounted) {
      setState(() {});
      _scheduleCarousel();
    }
  }

  /// 封面效果照 Han1meViewer VideoCardItem：圆角 12、横封面 16:9 /
  /// 竖封面 3:4、封面底部渐变叠播放量(左)+时长(右) 12sp、标题封面下方
  /// 2 行、作者+时间 11sp 一行。卡宽按 Han1meViewer 公式自适应（手机约 2.1 张），不压封面、无大空白。
  Widget _card(_AnimeVideo v, {double? width}) {
    // 可见卡片后台预取详情（限流），点开直接完整显示。
    _prefetchAnimeDetail(v.id);
    final scheme = Theme.of(context).colorScheme;
    final landscape = coverLandscapeFor('anime').value;
    final card = RepaintBoundary(
      child: InkWell(
        onTap: () => unawaited(_open(v)),
        borderRadius: BorderRadius.circular(12),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: ColoredBox(
            color: scheme.surface,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AspectRatio(
                  aspectRatio: landscape ? 16 / 9 : 3 / 4,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _maybeBlurCover(
                        context,
                        _AnimeCoverImage(
                          v,
                          landscape: landscape,
                          // 解码尺寸贴卡宽：横卡约168dp/竖卡约111dp。
                          cacheWidth: landscape ? 360 : 260,
                        ),
                      ),
                      if (v.views.isNotEmpty || v.duration.isNotEmpty)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.transparent,
                                  scheme.surfaceContainerHighest,
                                ],
                              ),
                            ),
                            child: Row(
                              children: [
                                if (v.views.isNotEmpty) ...[
                                  Icon(
                                    Icons.play_circle_outline_rounded,
                                    size: 14,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 2),
                                  Text(
                                    _unescape(v.views),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: scheme.onSurface,
                                    ),
                                  ),
                                ],
                                const Spacer(),
                                if (v.duration.isNotEmpty) ...[
                                  Icon(
                                    Icons.access_time_rounded,
                                    size: 14,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 2),
                                  Text(
                                    _unescape(v.duration),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: scheme.onSurface,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 5, 8, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        height: 37,
                        child: Text(
                          _unescape(v.title),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            height: 1.32,
                          ),
                        ),
                      ),
                      SizedBox(
                        height: 15,
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                _unescape(
                                  v.artist.isNotEmpty ? v.artist : v.meta,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                            if (v.uploadTime.isNotEmpty)
                              Text(
                                _unescape(v.uploadTime),
                                style: TextStyle(
                                  fontSize: 11,
                                  color: scheme.onSurface,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return width == null ? card : SizedBox(width: width, child: card);
  }

  void _openGroup(String title, String path) {
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) => _AnimeGroupPage(
          store: widget.store,
          title: title,
          path: path,
          cardBuilder: (v) => _card(v),
        ),
      ),
    );
  }

  /// 切换进动漫、内容未就绪时盖在内容区上的加载封面（猫耳娘抱 H）。
  /// 有缓存内容直接显示时不盖图；刷新保留旧内容时不盖。
  Widget _loadingCover() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 透明底 PNG（2.0.91 抠掉白底）：无卡片底色，
          // 直接透出自定义背景+蒙版，不再白框。
          Image.asset('assets/anime_loading.png', width: 180),
          const SizedBox(height: 14),
          Text(tr('动漫加载中…')),
        ],
      ),
    );
  }

  Widget _discover() {
    if (_loading) {
      return AnimatedSwitcher(
        duration: const Duration(milliseconds: 200),
        child: KeyedSubtree(
          key: const ValueKey('anime-loading'),
          child: _loadingCover(),
        ),
      );
    }
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.cloud_off_rounded, size: 48),
            const SizedBox(height: 12),
            Text(tr('动漫没加载出来')),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(_error!, textAlign: TextAlign.center),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: () => unawaited(_load()),
              icon: const Icon(Icons.refresh_rounded),
              label: Text(tr('重试')),
            ),
          ],
        ),
      );
    }
    if (_query.isNotEmpty) {
      if (_results.isEmpty) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.search_off_rounded, size: 44),
              const SizedBox(height: 12),
              Text(tr(_searchFailed ? '动漫没加载出来' : '没有搜到这个动漫')),
              if (_searchFailed) ...[
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () => unawaited(_load()),
                  icon: const Icon(Icons.refresh_rounded),
                  label: Text(tr('重试')),
                ),
              ],
            ],
          ),
        );
      }
      return ValueListenableBuilder<bool>(
        valueListenable: coverLandscapeFor('anime'),
        builder: (context, landscape, _) => PullRefresh(
          onRefresh: _load,
          child: GridView.builder(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 96),
            scrollCacheExtent: const ScrollCacheExtent.pixels(700),
            gridDelegate: _animeGridDelegate(context, landscape),
            itemCount: _results.length,
            itemBuilder: (context, i) => KeyedSubtree(
              key: ValueKey(_results[i].id),
              child: _card(_results[i]),
            ),
          ),
        ),
      );
    }
    // 轮播随机抽 6 部（_drawBanner），本次停留稳定不换位。
    final banner = _banner;
    final byTitle = {for (final g in _groups) g.$1: g.$2};
    return ValueListenableBuilder<bool>(
      valueListenable: coverLandscapeFor('anime'),
      builder: (context, landscape, _) => PullRefresh(
        onRefresh: _refreshDiscover,
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            // 轮播滑出可见区暂停自动播放，滑回来恢复。
            if (n.depth == 0 && n.metrics.axis == Axis.vertical) {
              final h = (MediaQuery.sizeOf(context).width - 32) * 9 / 16;
              _carouselVisible = n.metrics.pixels < h * .5;
            }
            return false;
          },
          child: ListView.builder(
            padding: const EdgeInsets.only(bottom: 96),
            // 上下各多留约两组预取：滑到即命中，滑回来不重建不重下。
            scrollCacheExtent: const ScrollCacheExtent.pixels(700),
            // 轮播 + 11 分组，只建可见组，滚动不掉帧。
            itemCount: 1 + _animeGroups.length,
            itemBuilder: (context, index) {
              if (index == 0) {
                if (banner.isEmpty) {
                  return const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: AspectRatio(aspectRatio: 16 / 9),
                  );
                }
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Listener(
                            onPointerDown: (_) => _carouselHold = true,
                            onPointerUp: (_) {
                              _carouselHold = false;
                              // 松手后约 5 秒恢复自动播放。
                              _carouselResumeAt = DateTime.now().add(
                                const Duration(seconds: 5),
                              );
                            },
                            onPointerCancel: (_) {
                              _carouselHold = false;
                              _carouselResumeAt = DateTime.now().add(
                                const Duration(seconds: 5),
                              );
                            },
                            child: PageView.builder(
                              controller: _carousel,
                              itemCount: banner.length,
                              onPageChanged: (i) {
                                // 到末张反向、到首张正向，来回走。
                                if (i >= banner.length - 1) _carouselDir = -1;
                                if (i <= 0) _carouselDir = 1;
                                setState(() => _carouselIndex = i);
                              },
                              itemBuilder: (context, i) {
                                final v = banner[i];
                                return InkWell(
                                  onTap: () => unawaited(_open(v)),
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      _maybeBlurCover(
                                        context,
                                        _AnimeCoverImage(
                                          v,
                                          landscape: true,
                                          cacheWidth: 800,
                                        ),
                                      ),
                                      Positioned(
                                        left: 0,
                                        right: 0,
                                        bottom: 0,
                                        height: 120,
                                        child: const DecoratedBox(
                                          decoration: BoxDecoration(
                                            gradient: LinearGradient(
                                              begin: Alignment.topCenter,
                                              end: Alignment.bottomCenter,
                                              colors: [
                                                Colors.transparent,
                                                Color(0xB3000000),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        left: 16,
                                        right: 16,
                                        bottom: 16,
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              _unescape(v.title),
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .titleLarge
                                                  ?.copyWith(
                                                    color: Colors.white,
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                            ),
                                            if (v.artist.isNotEmpty ||
                                                v.views.isNotEmpty)
                                              Text(
                                                [
                                                  if (v.artist.isNotEmpty)
                                                    _unescape(v.artist),
                                                  if (v.views.isNotEmpty)
                                                    _unescape(v.views),
                                                  if (v.uploadTime.isNotEmpty)
                                                    _unescape(v.uploadTime),
                                                ].join(' · '),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  color: Colors.white
                                                      .withValues(alpha: .8),
                                                  fontSize: 12,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                          ),
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: 8,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                for (var i = 0; i < banner.length; i++)
                                  AnimatedContainer(
                                    duration: const Duration(milliseconds: 200),
                                    curve: Curves.easeOutCubic,
                                    width: i == _carouselIndex ? 18 : 6,
                                    height: 6,
                                    margin: const EdgeInsets.symmetric(
                                      horizontal: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      color: i == _carouselIndex
                                          ? Colors.white
                                          : Colors.white.withValues(alpha: .5),
                                      borderRadius: BorderRadius.circular(3),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }
              final (title, path) = _animeGroups[index - 1];
              final items = byTitle[title] ?? const <_AnimeVideo>[];
              // Han1meViewer 同款：手机横滑显示 2.1 张，卡宽自适应
              // （393dp 屏约 168），未加载组占位同高不顶动。
              final cardWidth = _animeCardWidth(context, landscape);
              final rowHeight = _animeCardHeight(cardWidth, landscape);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 14, 12, 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: InkWell(
                            onTap: () => _openGroup(title, path),
                            child: Text(
                              tr(title),
                              style: Theme.of(context).textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.bold),
                            ),
                          ),
                        ),
                        InkWell(
                          onTap: () => _openGroup(title, path),
                          borderRadius: BorderRadius.circular(16),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            child: Text(
                              tr('更多'),
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.primary,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(
                    height: rowHeight,
                    child: items.isEmpty
                        ? ListView.separated(
                            scrollDirection: Axis.horizontal,
                            physics: const NeverScrollableScrollPhysics(),
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            itemCount: 3,
                            separatorBuilder: (_, _) =>
                                const SizedBox(width: 8),
                            itemBuilder: (_, _) => ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: SizedBox(
                                width: cardWidth,
                                child: ColoredBox(
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.surfaceContainerLow,
                                ),
                              ),
                            ),
                          )
                        : ListView.separated(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            scrollCacheExtent: const ScrollCacheExtent.pixels(
                              800,
                            ),
                            itemCount: items.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(width: 8),
                            itemBuilder: (context, i) => KeyedSubtree(
                              key: ValueKey(items[i].id),
                              child: _card(items[i], width: cardWidth),
                            ),
                          ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      // 右滑/返回不切分区，留在当前分区（用左上角箭头切换）。
      onPopInvokedWithResult: (didPop, _) {},
      child: Scaffold(
        body: SafeArea(
          top: false,
          bottom: false,
          child: Column(
            children: [
              HideTopOnScroll(
                frosted: false,
                child: TopGlass(
                  extendToStatusBar: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 6, 4, 6),
                    child: Row(
                      children: [
                        Text(
                          tr('动漫'),
                          style: Theme.of(context).textTheme.headlineMedium,
                        ),
                        const SectionArrow(),
                        const SizedBox(width: 4),
                        Expanded(
                          child: SearchBar(
                            controller: _search,
                            hintText: tr('搜索动漫'),
                            leading: const Icon(Icons.search_rounded),
                            trailing: [
                              if (_query.isNotEmpty)
                                IconButton(
                                  icon: const Icon(Icons.close_rounded),
                                  onPressed: () {
                                    _search.clear();
                                    setState(() {
                                      _query = '';
                                      _results = [];
                                      _searchFailed = false;
                                    });
                                    if (_groups.isEmpty) unawaited(_load());
                                  },
                                ),
                            ],
                            textInputAction: TextInputAction.search,
                            onSubmitted: (v) {
                              FocusManager.instance.primaryFocus?.unfocus();
                              setState(() => _query = v.trim());
                              widget.onSubTabChanged?.call(0);
                              unawaited(_load());
                            },
                          ),
                        ),
                        _blurToggleButton(context, widget.store),
                        CoverLayoutToggleButton(moduleKey: 'anime'),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: widget.subTab == 1
                    ? (_favorites.isEmpty
                          ? Center(child: Text(tr('收藏还是空的，点开动漫收藏吧')))
                          : ValueListenableBuilder<bool>(
                              valueListenable: coverLandscapeFor('anime'),
                              builder: (context, landscape, _) =>
                                  GridView.builder(
                                    padding: const EdgeInsets.fromLTRB(
                                      8,
                                      8,
                                      8,
                                      120,
                                    ),
                                    scrollCacheExtent:
                                        const ScrollCacheExtent.pixels(700),
                                    gridDelegate: _animeGridDelegate(
                                      context,
                                      landscape,
                                    ),
                                    itemCount: _favorites.length,
                                    itemBuilder: (context, i) => KeyedSubtree(
                                      key: ValueKey(_favorites[i].id),
                                      child: _card(_favorites[i]),
                                    ),
                                  ),
                            ))
                    : _discover(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 标签/作者搜索页：以该词搜索动漫，结果网格同主页，
/// 返回回详情。搜索结果走既有搜索缓存，重复点秒开。
class _AnimeSearchPage extends StatefulWidget {
  const _AnimeSearchPage({required this.query, required this.cardBuilder});
  final String query;
  final Widget Function(_AnimeVideo) cardBuilder;
  @override
  State<_AnimeSearchPage> createState() => _AnimeSearchPageState();
}

class _AnimeSearchPageState extends State<_AnimeSearchPage> {
  List<_AnimeVideo> _items = [];
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    final cached = _animeSearchCache[widget.query];
    if (cached != null) {
      _items = cached;
      _loading = false;
    }
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final items = await _fetchAnimeCards(
        '/search?query=${Uri.encodeQueryComponent(widget.query)}',
      );
      _animeSearchCache[widget.query] = items;
      _warmAnimeGroupCovers(items);
      if (mounted) {
        setState(() {
          _items = items;
          _loading = false;
          _failed = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _failed = _items.isEmpty;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final topInset = statusBarInset(context);
    return Scaffold(
      body: Stack(
        children: [
          Positioned(
            top: topInset,
            left: 0,
            right: 0,
            bottom: 0,
            child: ClipRect(
              child: Column(
                children: [
                  SizedBox(
                    height: kToolbarHeight,
                    child: Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.arrow_back_rounded),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        Expanded(
                          child: Text(
                            '${tr('搜索')}：${widget.query}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleLarge
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: _loading
                        ? const Center(child: CircularProgressIndicator())
                        : _items.isEmpty
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(tr(_failed ? '动漫没加载出来' : '没有搜到这个动漫')),
                                if (_failed) ...[
                                  const SizedBox(height: 12),
                                  FilledButton(
                                    onPressed: () {
                                      setState(() => _loading = true);
                                      unawaited(_load());
                                    },
                                    child: Text(tr('重试')),
                                  ),
                                ],
                              ],
                            ),
                          )
                        : ValueListenableBuilder<bool>(
                            valueListenable: coverLandscapeFor('anime'),
                            builder: (context, landscape, _) =>
                                GridView.builder(
                                  padding: const EdgeInsets.fromLTRB(
                                    8,
                                    8,
                                    8,
                                    96,
                                  ),
                                  scrollCacheExtent:
                                      const ScrollCacheExtent.pixels(700),
                                  gridDelegate: _animeGridDelegate(
                                    context,
                                    landscape,
                                  ),
                                  itemCount: _items.length,
                                  itemBuilder: (context, i) => KeyedSubtree(
                                    key: ValueKey(_items[i].id),
                                    child: widget.cardBuilder(_items[i]),
                                  ),
                                ),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 动漫独立分区页：预加载前两页直接显示，滚到底自动加载下一页。
class _AnimeGroupPage extends StatefulWidget {
  const _AnimeGroupPage({
    required this.store,
    required this.title,
    required this.path,
    required this.cardBuilder,
  });
  final LocalStore store;
  final String title;
  final String path;
  final Widget Function(_AnimeVideo) cardBuilder;
  @override
  State<_AnimeGroupPage> createState() => _AnimeGroupPageState();
}

class _AnimeGroupPageState extends State<_AnimeGroupPage> {
  List<_AnimeVideo> _items = [];
  int _page = 1;
  bool _loadingMore = false;
  bool _noMore = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _restoreAnimeGroupPages(widget.store);
    _items = [...?_animeGroupPages[widget.title]];
    // 缓存有两页量级就从第 3 页接着拉，否则补齐前两页。
    _page = _items.length > 30 ? 2 : 0;
    if (_items.isEmpty) {
      unawaited(_loadMore());
    } else {
      // 后台刷新第一页，旧内容保留显示不转圈、不冲更长缓存。
      unawaited(_refreshFirst());
    }
  }

  Future<void> _refreshFirst() async {
    try {
      final items = await _fetchAnimeCards(widget.path);
      _mergeAnimeGroupPage(widget.store, widget.title, items, replace: true);
      if (!mounted) return;
      setState(() => _items = [...?_animeGroupPages[widget.title]]);
    } catch (_) {}
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _noMore) return;
    _loadingMore = true;
    try {
      final next = _page + 1;
      final items = await _fetchAnimeCards(_animePagePath(widget.path, next));
      if (!mounted) return;
      final seen = _items.map((e) => e.id).toSet();
      final fresh = items.where((e) => seen.add(e.id)).toList();
      setState(() {
        _items = [..._items, ...fresh];
        _page = next;
        _noMore = fresh.isEmpty;
        _error = null;
      });
      _mergeAnimeGroupPage(widget.store, widget.title, items, replace: false);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = _items.isEmpty ? '$e' : null);
    } finally {
      _loadingMore = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: GlassAppBar(title: Text(tr(widget.title))),
      body: _items.isEmpty && _error == null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Image.asset('assets/anime_loading.png', width: 180),
                  const SizedBox(height: 14),
                  Text(tr('动漫加载中…')),
                ],
              ),
            )
          : _items.isEmpty
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(tr('动漫没加载出来')),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () {
                      setState(() => _error = null);
                      unawaited(_loadMore());
                    },
                    icon: const Icon(Icons.refresh_rounded),
                    label: Text(tr('重试')),
                  ),
                ],
              ),
            )
          : ValueListenableBuilder<bool>(
              valueListenable: coverLandscapeFor('anime'),
              builder: (context, landscape, _) =>
                  NotificationListener<ScrollNotification>(
                    onNotification: (n) {
                      if (n.metrics.extentAfter < 1400) {
                        unawaited(_loadMore());
                      }
                      return false;
                    },
                    child: PullRefresh(
                      onRefresh: _refreshFirst,
                      child: GridView.builder(
                        padding: const EdgeInsets.fromLTRB(8, 8, 8, 96),
                        scrollCacheExtent: const ScrollCacheExtent.pixels(700),
                        gridDelegate: _animeGridDelegate(context, landscape),
                        itemCount: _items.length,
                        itemBuilder: (context, i) => KeyedSubtree(
                          key: ValueKey(_items[i].id),
                          child: widget.cardBuilder(_items[i]),
                        ),
                      ),
                    ),
                  ),
            ),
    );
  }
}

/// 播放地址解析（照 Han1meViewer Parser.hanimeVideoVer2）：
/// <video id="player"> 的 <source src size> 为准，偏好画质
/// （默认 1080p）优先，其次高到低回退；无 source 时取脚本
/// const source；最后才
/// 全文 mp4/m3u8 兜底。此前全文正则取第一个且只带 Referer
/// 不带浏览器 UA，CDN 拒（实测异常 UA 返回 403，
/// 带浏览器 UA+Referer 返回 206 video/mp4）。

int? _animeQualityOf(String url) {
  final q = RegExp(r'(2160|1080|720|480|360|240)').firstMatch(url)?.group(1);
  return q == null ? null : int.parse(q);
}

String _animeQualityLabel(String url) {
  final q = _animeQualityOf(url);
  if (q == null) return '1080P';
  return q == 2160 ? '4K' : '${q}P';
}

List<String> _parseAnimeSources(String html, {int preferred = 1080}) {
  final bySize = <(int, String)>[];
  final playerAt = html.indexOf('id="player"');
  final seg = playerAt >= 0
      ? html.substring(playerAt, (playerAt + 4000).clamp(0, html.length))
      : html;
  for (final m in RegExp(r'<source[^>]+>').allMatches(seg)) {
    final tag = m.group(0)!;
    final src = RegExp(r'src="([^"]+)"').firstMatch(tag)?.group(1) ?? '';
    if (src.isEmpty) continue;
    final size =
        int.tryParse(RegExp(r'size="(\d+)"').firstMatch(tag)?.group(1) ?? '') ??
        0;
    bySize.add((size, src.replaceAll('&amp;', '&')));
  }
  final order = [preferred, 2160, 1080, 720, 480, 360, 240];
  bySize.sort((a, b) {
    int rank(int v) {
      final i = order.indexOf(v);
      return i < 0 ? order.length : i;
    }

    return rank(a.$1).compareTo(rank(b.$1));
  });
  final out = <String>[];
  void add(String u) {
    // 图片 CDN 域名改写同封面；视频 vdownload-N.hembed.com
    // 证书只有自身，照仓库警告绝不改写。
    final v = _rewriteAnimeCdnHost(u.trim());
    if (v.isNotEmpty && !out.contains(v)) out.add(v);
  }

  for (final e in bySize) {
    add(e.$2);
  }
  if (out.isEmpty) {
    final m = RegExp(r"const source = '(.+)'").firstMatch(html);
    if (m != null) add(m.group(1)!.replaceAll(r'\/', '/'));
  }
  if (out.isEmpty) {
    for (final m in RegExp(
      r"""https?://[^"'\s<>]+\.(?:mp4|m3u8)(?:\?[^"'\s<>]*)?""",
    ).allMatches(html.replaceAll(r'\/', '/'))) {
      add(m.group(0)!.replaceAll('&amp;', '&'));
    }
  }
  return out;
}

/// 动漫详情数据（照 Han1meViewer HanimeVideo 字段）：中文名、简介、
/// 播放量、上传时间、标签、作者、评分、系列剧集（选集）、相关推荐。
class _AnimeDetail {
  const _AnimeDetail({
    this.chineseTitle = '',
    this.intro = '',
    this.views = '',
    this.uploadTime = '',
    this.rating = '',
    this.artist = '',
    this.artistGenre = '',
    this.artistAvatar = '',
    this.tags = const [],
    this.playlistName = '',
    this.episodes = const [],
    this.related = const [],
  });
  final String chineseTitle;
  final String intro;
  final String views;
  final String uploadTime;
  final String rating;
  final String artist;
  final String artistGenre;
  final String artistAvatar;
  final List<String> tags;
  final String playlistName;
  final List<_AnimeVideo> episodes;
  final List<_AnimeVideo> related;

  Map<String, dynamic> toJson() => {
    'chineseTitle': chineseTitle,
    'intro': intro,
    'views': views,
    'uploadTime': uploadTime,
    'rating': rating,
    'artist': artist,
    'artistGenre': artistGenre,
    'artistAvatar': artistAvatar,
    'tags': tags,
    'playlistName': playlistName,
    'episodes': episodes.map((e) => e.toJson()).toList(),
    'related': related.map((e) => e.toJson()).toList(),
  };

  static _AnimeDetail fromJson(Map<String, dynamic> j) => _AnimeDetail(
    chineseTitle: (j['chineseTitle'] as String?) ?? '',
    intro: (j['intro'] as String?) ?? '',
    views: (j['views'] as String?) ?? '',
    uploadTime: (j['uploadTime'] as String?) ?? '',
    rating: (j['rating'] as String?) ?? '',
    artist: (j['artist'] as String?) ?? '',
    artistGenre: (j['artistGenre'] as String?) ?? '',
    artistAvatar: (j['artistAvatar'] as String?) ?? '',
    tags: ((j['tags'] as List?) ?? const []).cast<String>(),
    playlistName: (j['playlistName'] as String?) ?? '',
    episodes: ((j['episodes'] as List?) ?? const [])
        .map((e) => _AnimeVideo.fromJson((e as Map).cast<String, dynamic>()))
        .toList(),
    related: ((j['related'] as List?) ?? const [])
        .map((e) => _AnimeVideo.fromJson((e as Map).cast<String, dynamic>()))
        .toList(),
  );
}

String _stripTags(String s) => _unescape(s.replaceAll(RegExp(r'<[^>]+>'), ' '));

/// 解析 hanime 详情页（选择器照 Han1meViewer Parser.hanimeVideoVer2）：
/// shareBtn-title / video-caption-text / single-video-tag /
/// video-playlist-wrapper+playlist-scroll / related-tabcontent /
/// video-artist-name / likes-count+unlikes-count 算评分。
_AnimeDetail _parseAnimeDetail(String html, String currentId) {
  String pick(RegExp re) => _stripTags(re.firstMatch(html)?.group(1) ?? '');
  final intro = pick(
    RegExp(r'class="video-caption-text[^"]*"[^>]*>([\s\S]*?)</div>'),
  );
  // 中文名在简介块前一个元素里，取不到就不显示，不占位。
  var chineseTitle = '';
  final capAt = html.indexOf('video-caption-text');
  if (capAt > 0) {
    final before = html.substring((capAt - 600).clamp(0, capAt), capAt);
    final m = RegExp(r'>([^<>]{2,80})</').allMatches(before).toList();
    if (m.isNotEmpty) chineseTitle = _stripTags(m.last.group(1)!);
  }
  final views =
      RegExp(r'([\d.,]+\s*[万億亿]?\s*次)').firstMatch(html)?.group(1) ?? '';
  final uploadTime =
      RegExp(r'(\d{4}-\d{2}-\d{2})').firstMatch(html)?.group(1) ?? '';
  final likes = int.tryParse(
    RegExp(
          r'name="likes-count"[^>]*value="(\d+)"',
        ).firstMatch(html)?.group(1) ??
        RegExp(
          r'value="(\d+)"[^>]*name="likes-count"',
        ).firstMatch(html)?.group(1) ??
        '',
  );
  final unlikes = int.tryParse(
    RegExp(
          r'name="unlikes-count"[^>]*value="(\d+)"',
        ).firstMatch(html)?.group(1) ??
        '',
  );
  var rating = '';
  if (likes != null && unlikes != null && likes + unlikes > 0) {
    rating = '${(likes * 100 / (likes + unlikes)).round()}%';
  }
  final tags = <String>[];
  // 照 Han1meViewer：single-video-tag 只取带 href 的子链接文本；
  // add/remove 是收藏按钮不是标签，过滤掉。
  for (final m in RegExp(
    r'class="single-video-tag"[^>]*>\s*<a[^>]*href="[^"]*"[^>]*>([\s\S]*?)</a>',
  ).allMatches(html)) {
    final t = _stripTags(
      m.group(1)!,
    ).split(' (').first.replaceFirst('#', '').trim();
    if (t.isEmpty || t == 'add' || t == 'remove') continue;
    if (!tags.contains(t)) tags.add(t);
  }
  final artist = pick(RegExp(r'id="video-artist-name"[^>]*>([\s\S]*?)</'));
  var artistGenre = '';
  final artistAt = html.indexOf('video-artist-name');
  if (artistAt >= 0) {
    final seg = html.substring(
      artistAt,
      (artistAt + 500).clamp(0, html.length),
    );
    final parts = RegExp(r'>([^<>]{1,40})</')
        .allMatches(seg)
        .map((e) => _stripTags(e.group(1)!))
        .where((e) => e.isNotEmpty && e != artist)
        .toList();
    if (parts.isNotEmpty) artistGenre = parts.first;
  }
  final artistAvatar =
      RegExp(
        r'''<img[^>]+style="[^"]*border-radius:\s*50%[^"]*"[^>]*>''',
      ).firstMatch(html)?.group(0) ??
      '';
  final avatarUrl =
      RegExp(r'src="([^"]+)"').firstMatch(artistAvatar)?.group(1) ?? '';

  List<_AnimeVideo> segmentCards(String marker, int len) {
    final at = html.indexOf(marker);
    if (at < 0) return const [];
    final seg = html.substring(at, (at + len).clamp(0, html.length));
    return _parseAnimeCards(seg);
  }

  final playlistName = pick(
    RegExp(
      r'id="playlist-top-block"[\s\S]*?<h4[^>]*>\s*<a[^>]*>([\s\S]*?)</a>',
    ),
  );
  // 照 Han1meViewer Parser.hanimeVideoVer2：选集只取
  // video-playlist-wrapper 内 #playlist-scroll 的子条目
  // （新版 playlist-hover-wrap，data-href 为集链接）。
  // 此前从 wrapper 起截 60000 字符扫全部卡片，越过播放列表
  // 把相关推荐也算进集数（57 集真因）。
  var episodes = <_AnimeVideo>[];
  final wrapAt = html.indexOf('video-playlist-wrapper');
  final scrollAt = wrapAt < 0 ? -1 : html.indexOf('playlist-scroll', wrapAt);
  if (scrollAt >= 0) {
    var end = html.indexOf('related-tabcontent', scrollAt);
    if (end < 0) end = (scrollAt + 60000).clamp(0, html.length);
    final seg = html.substring(scrollAt, end);
    final blocks = RegExp(r'playlist-hover-wrap').allMatches(seg).toList();
    if (blocks.isNotEmpty) {
      for (var i = 0; i < blocks.length; i++) {
        final block = seg.substring(
          blocks[i].start,
          i + 1 < blocks.length ? blocks[i + 1].start : seg.length,
        );
        final id =
            RegExp(
              r'data-href="[^"]*/watch\?v=([A-Za-z0-9_-]+)',
            ).firstMatch(block)?.group(1) ??
            '';
        if (id.isEmpty) continue;
        final cover =
            RegExp(
              r'class="main-thumb"[^>]*src="([^"]+)"',
            ).firstMatch(block)?.group(1) ??
            RegExp(
              r'src="([^"]+)"[^>]*class="main-thumb"',
            ).firstMatch(block)?.group(1) ??
            '';
        final title = _stripTags(
          RegExp(
                r'class="video-title"[^>]*>\s*<a[^>]*>([\s\S]*?)</a>',
              ).firstMatch(block)?.group(1) ??
              '',
        );
        if (title.isEmpty) continue;
        String pickCls(String cls) => _stripTags(
          RegExp(
                'class="[^"]*$cls[^"]*"[^>]*>([\\s\\S]*?)<',
              ).firstMatch(block)?.group(1) ??
              '',
        );
        final stats = RegExp(
          r'class="stat-item"[^>]*>([\s\S]*?)</',
        ).allMatches(block).map((e) => _stripTags(e.group(1)!)).toList();
        episodes.add(
          _AnimeVideo(
            id,
            title,
            _sanitizeAnimeCover(
              cover.startsWith('http') || cover.isEmpty
                  ? cover
                  : 'https://www.hanime123.one$cover',
            ),
            '',
            duration: pickCls('duration'),
            views: stats.where((e) => e.contains('次')).firstOrNull ?? '',
            artist: _stripTags(
              RegExp(
                    r'class="meta-author"[^>]*>\s*<a[^>]*>([\s\S]*?)</a>',
                  ).firstMatch(block)?.group(1) ??
                  '',
            ),
            uploadTime: _stripTags(
              RegExp(
                    r'class="meta-stats"[^>]*>[\s\S]*?<span[^>]*>([\s\S]*?)</span>',
                  ).firstMatch(block)?.group(1) ??
                  '',
            ),
          ),
        );
      }
    } else {
      // 旧版结构兜底：仍只在 playlist-scroll 段内（已按
      // related-tabcontent 截断）解析卡片，不混入相关推荐。
      episodes = _parseAnimeCards(seg);
    }
  }
  // 选集去重；源站播放列表新集在前（如第2集排第一），按位置
  // 编号会把第二集标成 1。标题带集号时按集号升序排，选中态
  // 与实际播放集一致。解析不到系列就只有当前这一集。
  final seenEp = <String>{};
  episodes = [
    for (final v in episodes)
      if (seenEp.add(v.id)) v,
  ];
  int? epNo(String title) {
    final m = RegExp(
      r'第\s*(\d+)\s*[集话話]|(?:^|[\s\-_#])(\d+)\s*$',
    ).firstMatch(title.trim());
    if (m == null) return null;
    return int.tryParse(m.group(1) ?? m.group(2) ?? '');
  }

  final epNos = [for (final v in episodes) epNo(v.title)];
  if (episodes.length > 1 &&
      epNos.every((n) => n != null) &&
      epNos.toSet().length == epNos.length) {
    final order = List.generate(episodes.length, (i) => i)
      ..sort((a, b) => epNos[a]!.compareTo(epNos[b]!));
    episodes = [for (final i in order) episodes[i]];
  }
  var related = segmentCards(
    'related-tabcontent',
    60000,
  ).where((v) => v.id != currentId).toList();
  final seenRel = <String>{};
  related = [
    for (final v in related)
      if (seenRel.add(v.id)) v,
  ].take(18).toList();
  return _AnimeDetail(
    chineseTitle: chineseTitle,
    intro: intro,
    views: _unescape(views),
    uploadTime: uploadTime,
    rating: rating,
    artist: artist,
    artistGenre: artistGenre,
    artistAvatar: avatarUrl.startsWith('http')
        ? avatarUrl
        : (avatarUrl.isEmpty ? '' : 'https://hanime1.me$avatarUrl'),
    tags: tags,
    playlistName: playlistName,
    episodes: episodes,
    related: related,
  );
}

/// 动漫小卡（详情系列/相关推荐横滑用）：封面+播放量/时长+标题+作者时间，
/// 与主页卡同效果，宽按 Han1meViewer 公式。
Widget _animeMiniCard(
  BuildContext context,
  _AnimeVideo v, {
  required VoidCallback onTap,
  bool playing = false,
}) {
  final scheme = Theme.of(context).colorScheme;
  final width = _animeCardWidth(context);
  return SizedBox(
    width: width,
    child: RepaintBoundary(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: ColoredBox(
            color: playing ? scheme.primaryContainer : scheme.surface,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AspectRatio(
                  aspectRatio: 16 / 9,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _AnimeCoverImage(v, landscape: true),
                      if (playing)
                        const Positioned(
                          top: 6,
                          right: 6,
                          child: ColoredBox(
                            color: Colors.black54,
                            child: Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              child: Text(
                                '正在播放',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 5, 8, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        height: 37,
                        child: Text(
                          _unescape(v.title),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            height: 1.32,
                          ),
                        ),
                      ),
                      SizedBox(
                        height: 15,
                        child: Text(
                          [
                            if (v.artist.isNotEmpty) _unescape(v.artist),
                            if (v.duration.isNotEmpty) _unescape(v.duration),
                            if (v.views.isNotEmpty) _unescape(v.views),
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// 动漫详情页：点卡片先进这里（同短剧详情样式），立即播放/选集进播放页。
/// 整屏模糊封面渐变背景、顶栏上滑收起、透明占位不闪蓝白、
/// 先用卡片数据秒显，详情字段后到填入不顶动按钮。
class _AnimeDetailPage extends StatefulWidget {
  const _AnimeDetailPage({
    required this.video,
    required this.isFavorite,
    required this.onToggleFavorite,
    required this.onPlay,
    required this.onOpenDetail,
    required this.onSearch,
  });
  final _AnimeVideo video;
  final bool Function() isFavorite;
  final Future<void> Function() onToggleFavorite;
  final void Function(_AnimeVideo, void Function(_AnimeVideo)) onPlay;
  final void Function(_AnimeVideo) onOpenDetail;
  final void Function(String) onSearch;
  @override
  State<_AnimeDetailPage> createState() => _AnimeDetailPageState();
}

/// 动漫详情内存缓存：返回再进/系列跳转命中直接完整显示，
/// 不重演集数闪变与内容分段跳出。
final _animeDetailCache = <String, _AnimeDetail>{};

/// 详情磁盘缓存（preferences，最多 40 部）：重启后点开也直接
/// 完整显示，不再等网络。内存缓存命中同理。
LocalStore? _animeDetailStore;
bool _animeDetailDiskLoaded = false;

void _loadAnimeDetailDiskCache(LocalStore store) {
  _animeDetailStore = store;
  if (_animeDetailDiskLoaded) return;
  _animeDetailDiskLoaded = true;
  try {
    final raw = store.preferences.getString('anime_detail_cache_v1');
    if (raw == null || raw.isEmpty) return;
    final map = (jsonDecode(raw) as Map).cast<String, dynamic>();
    for (final e in map.entries) {
      _animeDetailCache[e.key] = _AnimeDetail.fromJson(
        (e.value as Map).cast<String, dynamic>(),
      );
    }
  } catch (_) {}
}

void _persistAnimeDetail(String id, _AnimeDetail d) {
  _animeDetailCache[id] = d;
  final store = _animeDetailStore;
  if (store == null) return;
  try {
    final entries = _animeDetailCache.entries.toList();
    final kept = entries.length > 40
        ? entries.sublist(entries.length - 40)
        : entries;
    unawaited(
      store.preferences.setString(
        'anime_detail_cache_v1',
        jsonEncode({for (final e in kept) e.key: e.value.toJson()}),
      ),
    );
  } catch (_) {}
}

/// 主页可见卡片后台预取详情：限流并发 2、单会话最多 40 部，
/// 不抢滚动/封面带宽；点开时多半已命中缓存直接完整显示。
final _animeDetailPrefetchSeen = <String>{};
int _animeDetailPrefetchRunning = 0;

void _prefetchAnimeDetail(String id) {
  if (_animeDetailCache.containsKey(id) ||
      _animeDetailPrefetchSeen.contains(id) ||
      _animeDetailPrefetchSeen.length >= 40 ||
      _animeDetailPrefetchRunning >= 2) {
    return;
  }
  _animeDetailPrefetchSeen.add(id);
  _animeDetailPrefetchRunning++;
  unawaited(() async {
    try {
      final html = await _fetchAnimeHtmlFast('/watch?v=$id');
      _persistAnimeDetail(id, _parseAnimeDetail(html, id));
    } catch (_) {
      _animeDetailPrefetchSeen.remove(id);
    } finally {
      _animeDetailPrefetchRunning--;
    }
  }());
}

class _AnimeDetailPageState extends State<_AnimeDetailPage>
    with SingleTickerProviderStateMixin {
  late _AnimeDetail _detail =
      _animeDetailCache[widget.video.id] ?? const _AnimeDetail();
  // 详情是否已定版（缓存命中或拉取完成/失败）：未定版前集数/
  // 选集/简介/标签只显同高骨架，不先按单集渲染再跳变
  // （共1集→共2集闪变真因）。
  late bool _settled = _animeDetailCache.containsKey(widget.video.id);
  bool _loadFailed = false;
  int _loadGen = 0;
  bool _introExpanded = false;
  String? _continueId;
  // 当前集跟随实际播放：选集/系列/继续播放播哪集高亮哪集，
  // 返回详情不回到进入时的第一集。
  late String _currentId = widget.video.id;

  void _play(_AnimeVideo ep) {
    setState(() {
      _currentId = ep.id;
      _continueId = ep.id;
    });
    // 播放页内切集原地切换不叠新页，切到哪集回调详情同步
    // 高亮/继续播放，退出只退播放页回到本详情。
    widget.onPlay(ep, (played) {
      if (mounted) {
        setState(() {
          _currentId = played.id;
          _continueId = played.id;
        });
      }
    });
  }

  late final _topHidden = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _topHidden.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final gen = ++_loadGen;
    try {
      final html = await _fetchAnimeHtmlFast(
        '/watch?v=${widget.video.id}',
      ).timeout(const Duration(seconds: 8));
      final d = _parseAnimeDetail(html, widget.video.id);
      _persistAnimeDetail(widget.video.id, d);
      for (final e in [...d.episodes, ...d.related]) {
        _registerAnimeCovers(e);
      }
      _warmAnimeCovers(d.episodes.take(12).map((v) => v.cover));
      _warmAnimeCovers(d.related.take(12).map((v) => v.cover));
      if (mounted && gen == _loadGen) {
        setState(() {
          _detail = d;
          _settled = true;
          _loadFailed = false;
        });
      }
    } catch (_) {
      // 详情拉不到不整页空白：卡片数据照常显示可播放，
      // 集数定版为单集并给重试入口，不无限骨架。
      if (mounted && gen == _loadGen) {
        setState(() {
          _settled = true;
          _loadFailed = true;
        });
      }
    }
  }

  bool _onScroll(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    if (n.metrics.pixels <= 0) {
      // 同值不赋值：AnimationController.value 无条件通知，
      // 已隐藏/已显示时每帧赋值会让顶栏 AnimatedBuilder
      // 跟着滚动逐帧重建。
      if (_topHidden.value != 0) _topHidden.value = 0;
    } else if (n is ScrollUpdateNotification && n.scrollDelta != null) {
      _topHidden.stop();
      final next = (_topHidden.value + n.scrollDelta! / 56).clamp(0.0, 1.0);
      if (next != _topHidden.value) _topHidden.value = next;
    } else if (n is ScrollEndNotification) {
      _topHidden.animateTo(
        _topHidden.value > .5 ? 1 : 0,
        curve: Curves.easeOutCubic,
      );
    }
    return false;
  }

  Widget _skeleton(BuildContext context, double width, double height) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: .55),
        borderRadius: BorderRadius.circular(6),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final v = widget.video;
    final d = _detail;
    final scheme = Theme.of(context).colorScheme;
    final surface = scheme.surface;
    final episodes = d.episodes.isNotEmpty ? d.episodes : [v];
    // 封面优先详情集数里的真实封面：卡片旧缓存封面可能失效/
    // 为空（白占位真因），详情回来后换真实横竖图并注册。
    final coverVideo = episodes.firstWhere(
      (e) => e.id == v.id,
      orElse: () => v,
    );
    _registerAnimeCovers(coverVideo);
    // 头顶安全区用 viewPadding（物理状态栏高度，不被壳层
    // Scaffold 消费清零）：此前 padding.top 在壳内导航里为 0，
    // 返回箭头与封面顶到状态栏、时间压在封面上重叠。
    final topInset = statusBarInset(context);
    final artist = d.artist.isNotEmpty ? d.artist : v.artist;
    final views = d.views.isNotEmpty ? d.views : v.views;
    final upload = d.uploadTime.isNotEmpty ? d.uploadTime : v.uploadTime;
    final fav = widget.isFavorite();
    return Scaffold(
      backgroundColor: Colors.transparent,
      // 背景整屏铺到最底部、底栏贴底不悬空：body 延伸到底栏
      // 下方，模糊渐变背景连续无断层（此前底栏下方大片空白）。
      extendBody: true,
      // 底栏贴最底：不用 SafeArea（壳层底部导航占位会经
      // MediaQuery.padding 重复算进来，按钮下空出一截），
      // 只留系统手势条 viewPadding + 10。
      bottomNavigationBar: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          8,
          16,
          10 + MediaQuery.viewPaddingOf(context).bottom,
        ),
        child: Row(
          children: [
            // 动漫暂不支持下载（下载系统是短剧模块的），按钮禁用态保留。
            IconButton.filledTonal(
              onPressed: null,
              icon: const Icon(Icons.download_rounded),
              tooltip: tr('动漫暂不支持下载'),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton.icon(
                onPressed: () => _play(
                  episodes.firstWhere(
                    (e) => e.id == _currentId,
                    orElse: () => v,
                  ),
                ),
                icon: const Icon(Icons.play_arrow_rounded),
                label: Text(
                  _continueId != null
                      ? '${tr('继续播放')} · ${tr('第')}${math.max(1, episodes.indexWhere((e) => e.id == _currentId) + 1)}${tr('集')}'
                      : tr('立即播放'),
                ),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
              ),
            ),
          ],
        ),
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRect(
                      child: FittedBox(
                        fit: BoxFit.cover,
                        child: SizedBox(
                          width: 160,
                          height: 90,
                          child: ImageFiltered(
                            imageFilter: ui.ImageFilter.blur(
                              sigmaX: 4.8,
                              sigmaY: 4.8,
                              tileMode: ui.TileMode.clamp,
                            ),
                            child: _AnimeCoverImage(
                              coverVideo,
                              landscape: true,
                              cacheWidth: 320,
                            ),
                          ),
                        ),
                      ),
                    ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            surface.withValues(alpha: .30),
                            surface.withValues(alpha: .62),
                            surface.withValues(alpha: .92),
                            surface,
                            surface,
                          ],
                          stops: const [0, .28, .5, .68, 1],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            top: topInset,
            left: 0,
            right: 0,
            bottom: 0,
            child: ClipRect(
              child: NotificationListener<ScrollNotification>(
                onNotification: _onScroll,
                child: ListView(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    kToolbarHeight + 8,
                    16,
                    // 底栏高度+安全区：最后一行不被遮、不留大空白。
                    86 + MediaQuery.viewPaddingOf(context).bottom,
                  ),
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: SizedBox(
                            width: 112,
                            height: 150,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                _AnimeCoverImage(coverVideo, landscape: false),
                                if (v.duration.isNotEmpty)
                                  Positioned(
                                    left: 0,
                                    right: 0,
                                    bottom: 0,
                                    child: ColoredBox(
                                      color: Colors.black45,
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 3,
                                        ),
                                        child: Text(
                                          _unescape(v.duration),
                                          textAlign: TextAlign.right,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 12,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _unescape(v.title),
                                style: Theme.of(context).textTheme.titleLarge
                                    ?.copyWith(fontWeight: FontWeight.w800),
                              ),
                              if (d.chineseTitle.isNotEmpty &&
                                  d.chineseTitle != v.title) ...[
                                const SizedBox(height: 4),
                                Text(
                                  d.chineseTitle,
                                  style: TextStyle(
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 8),
                              if (!_settled)
                                _skeleton(context, 92, 15)
                              else
                                Text(
                                  'hanime · ${tr('共')}${episodes.length}${tr('集')}',
                                  style: TextStyle(
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              if (d.rating.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Row(
                                  children: [
                                    const Icon(
                                      Icons.star_rounded,
                                      size: 18,
                                      color: Colors.amber,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      d.rating,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                              if (artist.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                InkWell(
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () =>
                                      widget.onSearch(_unescape(artist)),
                                  child: Row(
                                    children: [
                                      if (d.artistAvatar.isNotEmpty) ...[
                                        ClipOval(
                                          child: _AnimeAvatar(
                                            url: _rewriteAnimeCdnHost(
                                              d.artistAvatar,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                      ],
                                      Expanded(
                                        child: Text(
                                          [
                                            _unescape(artist),
                                            if (d.artistGenre.isNotEmpty)
                                              d.artistGenre,
                                          ].join(' · '),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                              const SizedBox(height: 12),
                              OutlinedButton.icon(
                                onPressed: () async {
                                  await widget.onToggleFavorite();
                                  if (mounted) setState(() {});
                                },
                                icon: Icon(
                                  fav
                                      ? Icons.bookmark_rounded
                                      : Icons.bookmark_border_rounded,
                                ),
                                label: Text(tr(fav ? '已追剧' : '追剧')),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (upload.isNotEmpty || views.isNotEmpty) ...[
                      const SizedBox(height: 18),
                      Text(
                        [
                          if (upload.isNotEmpty) '$upload ${tr('上线')}',
                          if (views.isNotEmpty)
                            '${tr('播放')}${_unescape(views)}',
                        ].join(' · '),
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                    ],
                    if (!_settled) ...[
                      // 简介/标签同高骨架：数据到了一次填入，
                      // 不分段跳出顶动选集。
                      const SizedBox(height: 12),
                      _skeleton(context, double.infinity, 16),
                      const SizedBox(height: 8),
                      _skeleton(context, double.infinity, 16),
                      const SizedBox(height: 8),
                      _skeleton(context, 220, 16),
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final w in [72.0, 56.0, 88.0, 64.0])
                            _skeleton(context, w, 32),
                        ],
                      ),
                    ],
                    if (_loadFailed) ...[
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              tr('详情没加载出来'),
                              style: TextStyle(color: scheme.onSurfaceVariant),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: () => unawaited(_load()),
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: Text(tr('重试')),
                          ),
                        ],
                      ),
                    ],
                    if (d.intro.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      AnimatedSize(
                        duration: const Duration(milliseconds: 250),
                        alignment: Alignment.topCenter,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              d.intro,
                              maxLines: _introExpanded ? null : 3,
                              overflow: _introExpanded
                                  ? null
                                  : TextOverflow.ellipsis,
                              style: Theme.of(
                                context,
                              ).textTheme.bodyLarge?.copyWith(height: 1.5),
                            ),
                            Align(
                              alignment: Alignment.centerRight,
                              child: TextButton(
                                onPressed: () => setState(
                                  () => _introExpanded = !_introExpanded,
                                ),
                                child: Text(
                                  tr(_introExpanded ? '收起简介' : '展开简介'),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (d.tags.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final t in d.tags)
                            ActionChip(
                              label: Text(t),
                              visualDensity: VisualDensity.compact,
                              onPressed: () => widget.onSearch(t),
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 20),
                    Row(
                      children: [
                        Text(
                          tr('选集'),
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                        const SizedBox(width: 8),
                        if (!_settled)
                          _skeleton(context, 36, 15)
                        else
                          Text(
                            '${episodes.length}${tr('集')}',
                            style: TextStyle(color: scheme.onSurfaceVariant),
                          ),
                      ],
                    ),
                    if (d.playlistName.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        d.playlistName,
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                    ],
                    const SizedBox(height: 12),
                    if (!_settled)
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          for (var i = 0; i < 2; i++)
                            _skeleton(context, 56, 56),
                        ],
                      )
                    else
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          for (var i = 0; i < episodes.length; i++)
                            SizedBox(
                              width: 56,
                              height: 56,
                              child: Material(
                                color: episodes[i].id == _currentId
                                    ? scheme.primary
                                    : scheme.surfaceContainerLow,
                                borderRadius: BorderRadius.circular(12),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(12),
                                  onTap: () => _play(episodes[i]),
                                  child: Center(
                                    child: Text(
                                      '${i + 1}',
                                      style: TextStyle(
                                        fontSize: 18,
                                        fontWeight: FontWeight.w700,
                                        color: episodes[i].id == _currentId
                                            ? scheme.onPrimary
                                            : scheme.onSurface,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    if (!_settled) ...[
                      const SizedBox(height: 24),
                      _skeleton(context, 96, 24),
                      const SizedBox(height: 12),
                      SizedBox(
                        height: _animeCardHeight(
                          _animeCardWidth(context),
                          true,
                        ),
                        child: Row(
                          children: [
                            _skeleton(
                              context,
                              _animeCardWidth(context),
                              _animeCardHeight(_animeCardWidth(context), true),
                            ),
                            const SizedBox(width: 8),
                            _skeleton(
                              context,
                              _animeCardWidth(context),
                              _animeCardHeight(_animeCardWidth(context), true),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (_settled && episodes.length > 1) ...[
                      const SizedBox(height: 24),
                      Text(
                        tr('系列视频'),
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        height: _animeCardHeight(
                          _animeCardWidth(context),
                          true,
                        ),
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: episodes.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
                          itemBuilder: (context, i) => _animeMiniCard(
                            context,
                            episodes[i],
                            playing: episodes[i].id == _currentId,
                            onTap: () {
                              if (episodes[i].id != _currentId) {
                                widget.onOpenDetail(episodes[i]);
                              }
                            },
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            top: topInset,
            left: 0,
            right: 0,
            child: AnimatedBuilder(
              animation: _topHidden,
              child: SizedBox(
                height: kToolbarHeight,
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back_rounded),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: Icon(
                        fav
                            ? Icons.bookmark_rounded
                            : Icons.bookmark_border_rounded,
                      ),
                      onPressed: () async {
                        await widget.onToggleFavorite();
                        if (mounted) setState(() {});
                      },
                    ),
                    IconButton(
                      tooltip: tr('刷新'),
                      icon: const Icon(Icons.refresh_rounded),
                      onPressed: () => unawaited(_load()),
                    ),
                    const SizedBox(width: 4),
                  ],
                ),
              ),
              builder: (context, child) {
                final t = _topHidden.value.clamp(0.0, 1.0);
                return ClipRect(
                  child: Align(
                    alignment: Alignment.topCenter,
                    heightFactor: 1 - t,
                    child: FractionalTranslation(
                      translation: Offset(0, -t),
                      child: ExcludeFocus(
                        excluding: t >= 1,
                        child: IgnorePointer(ignoring: t >= 1, child: child),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 播放源预检：Range 探活。返回 null=可试播；否则失败原因。
/// 实测 hanime123 jmpres：带 Referer+浏览器 UA 返回 206
/// video/mp4，无 Referer 返回防盗 m3u8（200 mpegurl）。
Future<String?> _probeAnimeSource(
  String url,
  Map<String, String> headers,
) async {
  try {
    final req = await _animeClient
        .getUrl(Uri.parse(url))
        .timeout(const Duration(seconds: 3));
    headers.forEach(req.headers.set);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1023');
    final resp = await req.close().timeout(const Duration(seconds: 3));
    final ct = resp.headers.contentType?.mimeType ?? '';
    // 只读首块就断开：此前 drain 等整段，源站忽略 Range 时
    // 等于把整个视频下完才开播，黑屏很久才加载。
    final sub = resp.listen((_) {}, onError: (_) {});
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await sub.cancel();
    if (resp.statusCode == 403 || resp.statusCode == 404) {
      return 'HTTP ${resp.statusCode}';
    }
    if (ct.contains('mpegurl') || ct.startsWith('text/')) {
      return '防盗响应 $ct';
    }
    return null;
  } catch (e) {
    return '$e';
  }
}

/// 并行预检全部清晰度源，按偏好画质优先序取探活成功者；
/// 此前逐源串行预检，720 慢时干等。
Future<List<(String, Map<String, String>)>> _probeAnimeSourcesParallel(
  List<String> urls,
  Map<String, String> headers,
) async {
  final results = await Future.wait([
    for (final u in urls) _probeAnimeSource(u, headers),
  ]);
  return [
    for (var i = 0; i < urls.length; i++)
      if (results[i] == null) (urls[i], headers),
  ];
}

/// 邻集预取专用串行预检：按偏好序逐个探、首个成功即停。
/// 此前邻集也并行探全部清晰度（上下两集最多十路 Range 请求）
/// 且在开播瞬间触发，与当前集抢带宽造成开播即卡。
Future<List<(String, Map<String, String>)>> _probeAnimeSourcesSequential(
  List<String> urls,
  Map<String, String> headers,
) async {
  for (final url in urls) {
    if (await _probeAnimeSource(url, headers) == null) {
      return [(url, headers)];
    }
  }
  return const [];
}

/// 原生播放页：解析播放地址后用应用内播放器播放，不打开网页。
class _AnimePlayPage extends StatefulWidget {
  const _AnimePlayPage({
    required this.store,
    required this.video,
    required this.isFavorite,
    required this.onToggleFavorite,
    this.onEpisodeChanged,
  });
  final LocalStore store;
  final _AnimeVideo video;
  final bool Function(_AnimeVideo) isFavorite;
  final Future<void> Function(_AnimeVideo) onToggleFavorite;
  final void Function(_AnimeVideo)? onEpisodeChanged;
  @override
  State<_AnimePlayPage> createState() => _AnimePlayPageState();
}

class _AnimePlayPageState extends State<_AnimePlayPage>
    with SingleTickerProviderStateMixin {
  // 当前集可变：选集/上下集原地切换重载，不再叠推新播放页
  // （叠页时退出先露上一集播放页、要退多次，看着像退不出去，
  // 连按又把详情一起退掉直达主页）。
  late _AnimeVideo _video = widget.video;
  bool _exiting = false;
  Player? _player;
  VideoController? _controller;
  AndroidExoPlayer? _exo;
  int _loadGen = 0;
  _AnimeDetail _detail = const _AnimeDetail();
  bool _loading = true;
  String? _error;
  // 进度/播放态走 ValueNotifier 只重建控件行，整页不每秒重建。
  bool _landscape = false;
  final _videoKey = GlobalKey();
  final _playing = ValueNotifier<bool>(false);
  final _status = ValueNotifier<String>('');
  double _rate = 1;
  bool _locked = false;
  bool _chrome = true;
  bool _immersive = false;
  bool _holding = false;
  String _quality = '1080P';
  // 偏好画质默认 1080p，横屏选项 480/720/1080/4K（支持才显示）。
  int _preferredQuality = 1080;
  List<int> _availableQualities = const [];
  // 清晰度/倍速小面板照抄短剧内嵌弹窗（非底部弹窗）。
  String? _popupPanel;
  final _qualityLink = LayerLink();
  final _speedLink = LayerLink();
  Duration _resumeAt = Duration.zero;
  String _hint = '';
  Timer? _chromeTimer;
  Timer? _tapTimer;
  Timer? _hintTimer;
  int _streak = 0;
  Timer? _streakTimer;
  int? _seekFrom;
  double _seekOffset = 0;
  double _swipeDy = 0;
  // 竖屏上下滑跟手（照短剧 PageView）：画面随手指位移、露出
  // 相邻集封面页，松手按位移/速度判定切集或回弹。
  final _swipeOffset = ValueNotifier<double>(0);
  late final _swipeAnim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 280),
  );
  double _animFrom = 0;
  double _animTo = 0;
  VoidCallback? _animDone;
  // 邻集播放地址预取缓存（照短剧 standby 预载）：切集直接
  // open 已探活地址，不再逐站取址+预检，切集即播不黑屏。
  final _sourceCache = <String, (String, Map<String, String>, String)>{};
  final _prefetching = <String>{};
  // 邻集预取节流：开播后先等当前集缓冲达标再预取（见
  // _maybePrefetchNeighbors），不再开播瞬间双集并发抢带宽。
  bool _prefetchArmed = false;
  bool _prefetchStarted = false;
  // 当前集候选源（按偏好序）：持续缓冲/报错时自动换下一个。
  List<(String, Map<String, String>)> _candidates = const [];
  int _candidateIndex = 0;
  bool _switchingCandidate = false;
  Timer? _bufferWatchdog;
  bool? _levelBrightness;
  double? _levelValue;
  final _position = ValueNotifier<Duration>(Duration.zero);
  final _duration = ValueNotifier<Duration>(Duration.zero);
  final _subs = <StreamSubscription<dynamic>>[];

  @override
  void initState() {
    super.initState();
    // 偏好画质跟随设置（此前动漫页写死 1080，设置不生效）。
    final quality = widget.store.playbackPreferences.quality;
    _preferredQuality = quality == 0 ? 1080 : quality;
    // 同短剧：进播放页默认竖屏，控件可切横屏全屏。
    unawaited(AppDevice.setPlayerOrientation(PlayerOrientation.lockedPortrait));
    _swipeAnim.addListener(() {
      final t = Curves.easeOutCubic.transform(_swipeAnim.value);
      _swipeOffset.value = _animFrom + (_animTo - _animFrom) * t;
    });
    _swipeAnim.addStatusListener((st) {
      if (st == AnimationStatus.completed) {
        final done = _animDone;
        _animDone = null;
        done?.call();
      }
    });
    unawaited(_load());
  }

  /// 系统栏同步照短剧：横屏全程沉浸式（顶栏自带电量/时间），
  /// 竖屏控件隐藏时沉浸式，控件显示恢复状态栏。否则控件隐藏
  /// 后状态栏时间/信号还留在上面。
  void _syncSystemBars(bool landscape) {
    final immersive =
        (Platform.isAndroid || Platform.isIOS) && (landscape || !_chrome);
    if (immersive == _immersive) return;
    _immersive = immersive;
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        immersive ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ).catchError((Object _) {}),
    );
  }

  void _toggleOrientation() {
    _landscape = !_landscape;
    // 复用短剧方向切换（AppDevice），只旋转不重载不丢进度。
    unawaited(
      AppDevice.setPlayerOrientation(
        _landscape ? PlayerOrientation.landscape : PlayerOrientation.portrait,
      ),
    );
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    // 退出恢复进入前方向（手机竖屏锁定/自动，AppDevice 统一）。
    _chromeTimer?.cancel();
    _tapTimer?.cancel();
    _hintTimer?.cancel();
    _streakTimer?.cancel();
    _bufferWatchdog?.cancel();
    _swipeAnim.dispose();
    _swipeOffset.dispose();
    unawaited(AppDevice.releaseOrientation());
    if (_immersive) {
      unawaited(
        SystemChrome.setEnabledSystemUIMode(
          SystemUiMode.edgeToEdge,
        ).catchError((Object _) {}),
      );
    }
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    unawaited(_player?.dispose());
    _playing.dispose();
    _status.dispose();
    _position.dispose();
    _duration.dispose();
    super.dispose();
  }

  void _animateSwipe(double to, {VoidCallback? done}) {
    _animFrom = _swipeOffset.value;
    _animTo = to;
    _animDone = done;
    _swipeAnim
      ..stop()
      ..reset()
      ..forward();
  }

  /// 预取相邻集播放地址（下一集优先）：取址+解析+探活在
  /// 后台完成并缓存，上下滑切集直接 open，不黑屏迟滞。
  /// 节流：受设置「预加载下一集」控制；开播后等当前集缓冲
  /// 领先达标才启动，上下集串行、每集串行探源，不再开播
  /// 瞬间多路并发与当前集抢带宽（开播即卡的主因之一）。
  void _armPrefetchNeighbors() {
    _prefetchArmed = true;
    _prefetchStarted = false;
    _maybePrefetchNeighbors();
  }

  void _maybePrefetchNeighbors() {
    if (!_prefetchArmed || _prefetchStarted || !mounted) return;
    if (!widget.store.playbackPreferences.preload) return;
    final player = _player;
    if (player == null || _loading || _error != null) return;
    final state = player.state;
    final durationMs = state.duration.inMilliseconds;
    if (durationMs <= 0) return;
    final ready = preloadBufferReady(
      aheadMs: state.buffer.inMilliseconds - state.position.inMilliseconds,
      remainingMs: durationMs - state.position.inMilliseconds,
      buffering: state.buffering,
      playing: state.playing,
    );
    // 缓冲始终不达标（线路慢）时不预取，优先保当前集；
    // 切集时走正常解析。位置事件会反复进来复查。
    if (!ready) return;
    _prefetchStarted = true;
    unawaited(_prefetchNeighbors());
  }

  Future<void> _prefetchNeighbors() async {
    final eps = _detail.episodes;
    final idx = _epIndex;
    for (final i in [idx + 1, idx - 1]) {
      if (!mounted) return;
      // 暂停/停播后不再预取下一集：非播放不消耗订阅流量。
      if (!(_player?.state.playing ?? false)) return;
      if (i < 0 || i >= eps.length) continue;
      final ep = eps[i];
      if (_sourceCache.containsKey(ep.id) || !_prefetching.add(ep.id)) {
        continue;
      }
      try {
        final (base, html) = await _fetchAnimeHtmlFastBase('/watch?v=${ep.id}');
        final parsed = _parseAnimeDetail(html, ep.id);
        _persistAnimeDetail(ep.id, parsed);
        final headers = {
          'Referer': '$base/watch?v=${ep.id}',
          'User-Agent': _animeImageHeaders['User-Agent']!,
        };
        final ok = await _probeAnimeSourcesSequential(
          _parseAnimeSources(html, preferred: _preferredQuality),
          headers,
        );
        if (ok.isNotEmpty) {
          final url = ok.first.$1;
          _sourceCache[ep.id] = (url, headers, _animeQualityLabel(url));
        }
      } catch (_) {
      } finally {
        _prefetching.remove(ep.id);
      }
    }
  }

  /// 持续缓冲/报错自动换候选源（线路）：保留当前进度打开
  /// 下一个候选地址；无候选或开关关闭时不动作。
  Future<void> _switchCandidate() async {
    if (_switchingCandidate || _loading || _error != null) return;
    if (!widget.store.playbackPreferences.resolveRetry) return;
    final player = _player;
    if (player == null || _candidateIndex + 1 >= _candidates.length) return;
    _switchingCandidate = true;
    final resume = _position.value;
    final next = _candidates[++_candidateIndex];
    try {
      await _applyAnimePlaybackProxy(player);
      await player
          .open(_animeMedia(next.$1, next.$2))
          .timeout(const Duration(seconds: 8));
      if (resume > Duration.zero) {
        await player.seek(resume);
      }
      if (mounted) {
        setState(() => _quality = _animeQualityLabel(next.$1));
      }
      _sourceCache[_video.id] = (next.$1, next.$2, _quality);
    } catch (_) {
      // 换源也失败：清缓存让用户重试时重新解析。
      _sourceCache.remove(_video.id);
    } finally {
      _switchingCandidate = false;
    }
  }

  void _armBufferWatchdog(bool buffering) {
    _bufferWatchdog?.cancel();
    if (!buffering) return;
    _bufferWatchdog = Timer(const Duration(seconds: 12), () {
      if (!mounted || _loading || _error != null) return;
      if (_player?.state.buffering != true) return;
      unawaited(_switchCandidate());
    });
  }

  Future<void> _load({int attempt = 0}) async {
    final gen = ++_loadGen;
    final video = _video;
    bool alive() => mounted && gen == _loadGen && _video.id == video.id;
    try {
      MediaKit.ensureInitialized();
      // 同短剧默认引擎/Han1meViewer：Android 用 ExoPlayer 内核，
      // 此前裸 Player() 是 mpv，jmpres 地址带令牌逗号路径+
      // Referer 头在 mpv 下卡死黑屏。非 Android 用配置好的 mpv。
      final bufferMode = widget.store.playbackPreferences.bufferMode;
      final player =
          _player ??
          (Platform.isAndroid
              ? Player(
                  configuration: const PlayerConfiguration(),
                  platformPlayer: AndroidExoPlayer(
                    configuration: const PlayerConfiguration(),
                    bufferMode: bufferMode,
                  ),
                )
              : Player(
                  configuration: PlayerConfiguration(
                    bufferSize: bufferMode.mpvDemuxerMaxBytes,
                  ),
                ));
      // 闪退真因：Android ExoPlayer 是自定义 PlatformPlayer，短剧
      // 从不给它建 media_kit VideoController（那是 mpv 的渲染
      // 控制器，会拿 ExoPlayer 的 id 当 mpv handle 去查解码器/
      // 建 Surface，原生层崩溃）。短剧 ExoPlayer 走自有
      // SurfaceView/Texture 渲染（player_video.dart _ExoVideo），
      // 动漫照此：Android 不建 VideoController，只用 _exo 渲染；
      // 非 Android mpv 才建 VideoController。
      final isNewPlayer = _player == null;
      _player = player;
      final platform = player.platform;
      _exo = platform is AndroidExoPlayer ? platform : null;
      final controller =
          _controller ?? (_exo == null ? VideoController(player) : null);
      _controller = controller;
      if (isNewPlayer && player.platform is NativePlayer) {
        final native = player.platform as NativePlayer;
        for (final (name, value) in [
          ('cache', 'yes'),
          ('cache-secs', '${bufferMode.mpvCacheSecs}'),
          ('demuxer-readahead-secs', '${bufferMode.mpvCacheSecs}'),
          ('demuxer-max-back-bytes', '${bufferMode.mpvDemuxerMaxBackBytes}'),
        ]) {
          try {
            await native.setProperty(name, value);
          } catch (_) {}
        }
      }
      if (isNewPlayer) {
        _subs.add(
          player.stream.playing.listen((v) {
            if (!mounted) return;
            _playing.value = v;
            if (v && !_locked) {
              // 播放中默认隐藏全部控件（照 guoapp 原版）：开播/
              // 切集后自动隐藏，点屏幕才显示进度集数。
              _chromeTimer?.cancel();
              _chromeTimer = Timer(const Duration(milliseconds: 2500), () {
                if (mounted && _playing.value && !_locked) {
                  setState(() => _chrome = false);
                }
              });
            }
          }),
        );
        _subs.add(
          player.stream.position.listen((v) {
            if (mounted && v.inSeconds != _position.value.inSeconds) {
              _position.value = v;
            }
            _maybePrefetchNeighbors();
          }),
        );
        _subs.add(player.stream.buffering.listen(_armBufferWatchdog));
        _subs.add(
          player.stream.error.listen((_) {
            if (!_loading && _error == null) {
              unawaited(_switchCandidate());
            }
          }),
        );
        _subs.add(
          player.stream.duration.listen((v) {
            if (mounted) _duration.value = v;
          }),
        );
      }
      // 预取命中：直接 open 已探活地址，跳过逐站取址+预检，
      // 上下滑切集即播；失败清缓存走正常逐站链路。
      final cached = _sourceCache[video.id];
      if (cached != null) {
        var failed = false;
        final errSub = player.stream.error.listen((_) => failed = true);
        _duration.value = Duration.zero;
        final deadline = DateTime.now().add(const Duration(seconds: 12));
        try {
          await _applyAnimePlaybackProxy(player);
          await player
              .open(_animeMedia(cached.$1, cached.$2))
              .timeout(const Duration(seconds: 8));
          while (!failed && DateTime.now().isBefore(deadline)) {
            if (_duration.value > Duration.zero || _playing.value) break;
            await Future<void>.delayed(const Duration(milliseconds: 120));
          }
        } catch (_) {
          failed = true;
        } finally {
          unawaited(errSub.cancel());
        }
        if (!alive()) return;
        if (!failed && (_duration.value > Duration.zero || _playing.value)) {
          _quality = cached.$3;
          if (_detail.episodes.isEmpty) {
            final d = _animeDetailCache[video.id];
            if (d != null) setState(() => _detail = d);
          }
          setState(() {
            _loading = false;
            _error = null;
          });
          _applyResume(player);
          _armPrefetchNeighbors();
          return;
        }
        _sourceCache.remove(video.id);
      }
      Object? lastError;
      // 多站并行竞速取址（主源先行、1.2 秒未回竞速备用），
      // 不再逐站串行每站等满 6 秒；清晰度源并行预检，
      // 探活成功的按优先序逐个 open，首帧超时切下一个。
      _status.value = '${tr('正在连接播放源')}…';
      final (base, html) = await _fetchAnimeHtmlFastBase(
        '/watch?v=${video.id}',
      );
      if (!alive()) return;
      final parsed = _parseAnimeDetail(html, video.id);
      _persistAnimeDetail(video.id, parsed);
      setState(() => _detail = parsed);
      final headers = {
        'Referer': '$base/watch?v=${video.id}',
        'User-Agent': _animeImageHeaders['User-Agent']!,
      };
      final candidates = await _probeAnimeSourcesParallel(
        _parseAnimeSources(html, preferred: _preferredQuality),
        headers,
      );
      _availableQualities = [
        for (final q in const [2160, 1080, 720, 480])
          if (candidates.any((c) => _animeQualityOf(c.$1) == q)) q,
      ];
      if (!alive()) return;
      if (candidates.isEmpty) {
        throw StateError('no playable source');
      }
      for (final (url, hdrs) in candidates) {
        if (!alive()) return;
        var failed = false;
        final errSub = player.stream.error.listen((_) => failed = true);
        _duration.value = Duration.zero;
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        try {
          await _applyAnimePlaybackProxy(player);
          await player
              .open(_animeMedia(url, hdrs))
              .timeout(const Duration(seconds: 8));
          while (!failed && DateTime.now().isBefore(deadline)) {
            if (_duration.value > Duration.zero || _playing.value) break;
            await Future<void>.delayed(const Duration(milliseconds: 120));
          }
        } catch (e) {
          failed = true;
          lastError = e;
        } finally {
          unawaited(errSub.cancel());
        }
        if (!alive()) return;
        if (!failed && (_duration.value > Duration.zero || _playing.value)) {
          _quality = _animeQualityLabel(url);
          _candidates = candidates;
          _candidateIndex = candidates.indexWhere((c) => c.$1 == url);
          _sourceCache[video.id] = (url, hdrs, _quality);
          setState(() {
            _loading = false;
            _error = null;
          });
          _applyResume(player);
          _armPrefetchNeighbors();
          return;
        }
        lastError ??= StateError('source timeout/failed');
        try {
          await player.stop().timeout(const Duration(seconds: 3));
        } catch (_) {}
      }
      throw lastError ?? StateError('no playable source');
    } catch (e) {
      if (!alive()) return;
      // 解析失败自动重试一次（退避 1 秒）：多站竞速偶发全灭
      // 时第二次常成功；开关关闭则直接报错等用户重试。
      if (attempt < 1 && widget.store.playbackPreferences.resolveRetry) {
        _sourceCache.remove(video.id);
        await Future<void>.delayed(const Duration(seconds: 1));
        if (!alive()) return;
        await _load(attempt: attempt + 1);
        return;
      }
      setState(() {
        _loading = false;
        // 错误态不展示域名/地址，只给可重试提示。
        _error = tr('播放失败，请重试');
      });
    }
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Widget _playerSurface() {
    // 原比例不变形：按实际视频尺寸 contain 等比居中，黑边补齐
    // （照短剧 PlayerVideo 用 videoDisplaySize 计算尺寸）。
    final Widget inner;
    if (_loading) {
      // 首帧前显示封面加转圈，不再纯黑屏干等；不显示源文字。
      inner = Stack(
        fit: StackFit.expand,
        children: [
          _AnimeCoverImage(_video, landscape: true, cacheWidth: 800),
          const ColoredBox(color: Color(0x66000000)),
          const Center(child: CircularProgressIndicator()),
        ],
      );
    } else if (_error != null) {
      inner = Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                tr('播放地址没解析出来'),
                style: const TextStyle(color: Colors.white),
              ),
              const SizedBox(height: 8),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
              const SizedBox(height: 14),
              FilledButton(
                onPressed: () {
                  setState(() {
                    _loading = true;
                    _error = null;
                  });
                  unawaited(_load());
                },
                child: Text(tr('重试')),
              ),
            ],
          ),
        ),
      );
    } else if (_player == null) {
      inner = const SizedBox.shrink();
    } else {
      final player = _player!;
      inner = StreamBuilder(
        stream: player.stream.videoParams,
        initialData: player.state.videoParams,
        builder: (context, snapshot) => LayoutBuilder(
          builder: (context, constraints) {
            final box = constraints.biggest;
            final source = videoDisplaySize(snapshot.requireData);
            final Size size;
            if (source == null || box.isEmpty || !box.isFinite) {
              size = box;
            } else {
              final scale = math.min(
                box.width / source.width,
                box.height / source.height,
              );
              size = Size(source.width * scale, source.height * scale);
            }
            return Center(
              child: SizedBox(
                width: size.width,
                height: size.height,
                child: _exo != null
                    ? _AnimeExoSurface(key: _videoKey, platform: _exo!)
                    : Video(
                        key: _videoKey,
                        controller: _controller!,
                        controls: NoVideoControls,
                        fit: BoxFit.contain,
                        fill: Colors.black,
                      ),
              ),
            );
          },
        ),
      );
    }
    // 缓冲期转圈提示（首帧后黑屏缓冲不再无提示干等）。
    final player = _player;
    if (player == null || _loading || _error != null) {
      return ColoredBox(color: Colors.black, child: inner);
    }
    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          inner,
          StreamBuilder<bool>(
            stream: player.stream.buffering,
            initialData: player.state.buffering,
            builder: (_, snap) => snap.data == true
                ? const Center(child: CircularProgressIndicator())
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  int get _epIndex {
    final i = _detail.episodes.indexWhere((e) => e.id == _video.id);
    return i < 0 ? 0 : i;
  }

  int get _epCount => _detail.episodes.isEmpty ? 1 : _detail.episodes.length;

  void _playEpisode(int i) {
    if (i < 0 || i >= _detail.episodes.length || _exiting) return;
    final ep = _detail.episodes[i];
    if (ep.id == _video.id) return;
    // 原地切集：同一播放页重载新集，栈里始终只有一个播放页，
    // 退出一次回详情；详情高亮经回调同步实际集。
    setState(() {
      _video = ep;
      _detail = _animeDetailCache[ep.id] ?? _detail;
      // 切集保留上一帧画面直到新集出帧，不置黑屏加载
      // （此前 _loading=true 整页黑屏转圈，切集迟滞）。
      _loading = _player == null;
      _error = null;
    });
    _position.value = Duration.zero;
    _duration.value = Duration.zero;
    _candidates = const [];
    _candidateIndex = 0;
    _prefetchArmed = false;
    _prefetchStarted = false;
    _bufferWatchdog?.cancel();
    widget.onEpisodeChanged?.call(ep);
    unawaited(_load());
  }

  /// 唯一退出出口：只退播放页回详情。防连按/手势+按钮双触发
  /// 把详情一起 pop 掉直达主页；锁屏时先解锁亮控件，下一下
  /// 返回才退出（照短剧锁定逻辑，不卡死）。
  void _exit() {
    if (_exiting || !mounted) return;
    if (_locked) {
      setState(() {
        _locked = false;
        _chrome = true;
      });
      _wakeChrome();
      return;
    }
    if (ModalRoute.of(context)?.isCurrent != true) return;
    _exiting = true;
    _chromeTimer?.cancel();
    _tapTimer?.cancel();
    Navigator.of(context).pop();
  }

  /// 两段返回（短剧动漫一致）：横屏返回先退回竖屏播放，
  /// 竖屏再返回才退详情页。
  void _back() {
    if (_locked) {
      _exit();
      return;
    }
    if (_landscape) {
      _landscape = false;
      unawaited(AppDevice.setPlayerOrientation(PlayerOrientation.portrait));
      if (mounted) setState(() {});
      return;
    }
    _exit();
  }

  void _exitHome() {
    if (_exiting || !mounted) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    _exiting = true;
    Navigator.of(context).popUntil((r) => r.isFirst);
  }

  /// 选集弹窗与短剧同步：横屏右侧 360 抽屉滑入、竖屏底部
  /// 面板（把手+60%高），同 SheetHeader 与 EpisodeGrid。
  void _episodeSheet() {
    final episodes = [
      for (var i = 0; i < _epCount; i++)
        Episode({'title': '${i + 1}', 'currentEpisode': i + 1}, i + 1),
    ];
    Widget body(BuildContext sheetContext) {
      final colors = Theme.of(sheetContext).colorScheme;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader(
            children: [
              Text(tr('选集'), style: sheetTitle),
              Expanded(
                child: Text(
                  tr('共 {0} 集', [_epCount]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
              IconButton(
                onPressed: () => Navigator.of(sheetContext).pop(),
                icon: const Icon(Icons.close_rounded),
                tooltip: tr('关闭'),
              ),
            ],
          ),
          Expanded(
            child: EpisodeGrid(
              episodes: episodes,
              current: _epIndex,
              selecting: false,
              selected: const {},
              touch: true,
              onSelectionChanged: () {},
              onPick: (index) {
                Navigator.of(sheetContext).pop();
                if (index != _epIndex) _playEpisode(index);
              },
            ),
          ),
        ],
      );
    }

    if (_landscape) {
      final theme = playerTheme(context);
      showGeneralDialog<void>(
        context: context,
        barrierDismissible: true,
        barrierLabel: MaterialLocalizations.of(
          context,
        ).modalBarrierDismissLabel,
        barrierColor: const Color(0x4D000000),
        transitionDuration: const Duration(milliseconds: 260),
        pageBuilder: (dialogContext, _, _) => Theme(
          data: theme,
          child: Align(
            alignment: Alignment.centerRight,
            child: Material(
              color: theme.colorScheme.surfaceContainerLow.withValues(
                alpha: .94,
              ),
              child: SizedBox(
                width: 360,
                height: double.infinity,
                child: Padding(
                  padding: EdgeInsets.only(
                    right: MediaQuery.viewPaddingOf(dialogContext).right,
                    top: 8,
                  ),
                  child: body(dialogContext),
                ),
              ),
            ),
          ),
        ),
        transitionBuilder: (_, animation, _, child) => SlideTransition(
          position: Tween(
            begin: const Offset(1, 0),
            end: Offset.zero,
          ).animate(animation.drive(CurveTween(curve: Curves.easeOut))),
          child: child,
        ),
      );
    } else {
      showPlayerSheet(context, body);
    }
  }

  Widget _topBar({required bool landscape}) {
    // 对齐短剧顶栏：返回/主页 48、剧名两行（16 w700 + 第X集
    // 12 白78%）、收藏书签加号/实心、锁屏；横屏另有电量/时间/
    // 画中画/设置（网速无数据源不假装显示）。
    final fav = widget.isFavorite(_video);
    const shadow = [Shadow(color: Color(0x66000000), blurRadius: 2)];
    Widget iconBtn(
      IconData icon,
      String tip,
      VoidCallback? fn, {
      Color color = Colors.white,
      double size = 24,
    }) => IconButton(
      icon: Icon(icon, color: color, size: size),
      tooltip: tip,
      style: IconButton.styleFrom(
        fixedSize: const Size.square(48),
        padding: EdgeInsets.zero,
      ),
      onPressed: fn,
    );
    return Row(
      children: [
        iconBtn(
          Icons.arrow_back_rounded,
          tr('返回'),
          // 两段返回：横屏先退竖屏播放，竖屏再退详情页。
          _back,
        ),
        iconBtn(Icons.home_rounded, tr('主页'), _exitHome),
        const SizedBox(width: 4),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _unescape(_video.title),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  shadows: shadow,
                ),
              ),
              Text(
                '${tr('第')} ${_epIndex + 1} ${tr('集')}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: .78),
                  fontSize: 12,
                  shadows: shadow,
                ),
              ),
            ],
          ),
        ),
        iconBtn(
          fav ? Icons.bookmark_rounded : Icons.bookmark_add_outlined,
          tr(fav ? '已追剧' : '追剧'),
          () async {
            await widget.onToggleFavorite(_video);
            if (mounted) setState(() {});
          },
          color: fav
              ? Theme.of(context).colorScheme.primaryFixedDim
              : Colors.white,
          size: landscape ? 22 : 24,
        ),
        if (landscape) ...[
          const SizedBox(width: 8),
          const _AnimeBatteryClock(),
          const SizedBox(width: 4),
          iconBtn(Icons.picture_in_picture_alt_rounded, tr('小窗'), () {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(tr('动漫暂不支持小窗'))));
          }),
          iconBtn(Icons.settings_rounded, tr('播放设置'), _settingsSheet),
        ] else
          iconBtn(
            _locked ? Icons.lock_rounded : Icons.lock_open_rounded,
            tr('锁屏'),
            () => setState(() {
              _locked = !_locked;
              _chrome = !_locked;
            }),
          ),
      ],
    );
  }

  // 右边竖排列表照短剧：实际档位（含 4K，支持才显示）加自动。
  List<int> get _qualityOptions => [
    ...(_availableQualities.isEmpty
        ? const [1080, 720, 480]
        : _availableQualities),
    0,
  ];

  void _applyResume(Player player) {
    if (_resumeAt <= Duration.zero) return;
    final at = _resumeAt;
    _resumeAt = Duration.zero;
    unawaited(player.seek(at));
  }

  void _switchQuality(int quality) {
    if (quality == _preferredQuality && !_loading) return;
    _preferredQuality = quality;
    _quality = quality == 0
        ? tr('自动')
        : quality == 2160
        ? '4K'
        : '${quality}P';
    _resumeAt = _position.value;
    _sourceCache.remove(_video.id);
    setState(() {
      _loading = true;
      _error = null;
    });
    unawaited(_load());
  }

  void _qualitySheet() =>
      setState(() => _popupPanel = _popupPanel == 'quality' ? null : 'quality');

  /// 小面板照抄短剧 _popup/_options：深色竖排、选中主色加粗，
  /// 锚定按钮上方，只小面板不全屏变暗、无拖拽横线。
  Widget _animePopup() {
    final colors = Theme.of(context).colorScheme;
    Widget options<T>(
      List<T> values,
      T selected,
      String Function(T) label,
      void Function(T) onSelected,
    ) => IntrinsicWidth(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final value in values)
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                setState(() => _popupPanel = null);
                onSelected(value);
              },
              child: Container(
                height: 36,
                constraints: const BoxConstraints(minWidth: 72),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                child: Text(
                  label(value),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: value == selected
                        ? FontWeight.w700
                        : FontWeight.w500,
                    color: value == selected ? colors.primary : Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    return Material(
      color: const Color(0xE0141414),
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: _popupPanel == 'speed'
            ? options<double>(
                const [2.0, 1.5, 1.25, 1.0, 0.75, 0.5],
                _rate,
                (v) => '${v}x',
                (v) {
                  _rate = v;
                  if (_player != null) unawaited(_player!.setRate(v));
                  if (mounted) setState(() {});
                },
              )
            : options<int>(
                _qualityOptions,
                _preferredQuality,
                (q) => q == 0
                    ? tr('自动')
                    : q == 2160
                    ? '4K'
                    : '${q}P',
                _switchQuality,
              ),
      ),
    );
  }

  /// 播放设置弹窗与短剧同步：横屏右侧抽屉、竖屏底部面板，
  /// 同 SheetHeader；内容清晰度+倍速选项。
  void _settingsSheet() {
    Widget body(BuildContext sheetContext) {
      final colors = Theme.of(sheetContext).colorScheme;
      Widget label(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Text(
          text,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: colors.onSurfaceVariant,
          ),
        ),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          SheetHeader(
            children: [
              Expanded(child: Text(tr('播放设置'), style: sheetTitle)),
              IconButton(
                onPressed: () => Navigator.of(sheetContext).pop(),
                icon: const Icon(Icons.close_rounded),
                tooltip: tr('关闭'),
              ),
            ],
          ),
          label(tr('清晰度')),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final q in _qualityOptions)
                  ChoiceChip(
                    label: Text(
                      q == 0
                          ? tr('自动')
                          : q == 2160
                          ? '4K'
                          : '${q}P',
                    ),
                    selected: _preferredQuality == q,
                    onSelected: (_) {
                      Navigator.of(sheetContext).pop();
                      _switchQuality(q);
                    },
                  ),
              ],
            ),
          ),
          label(tr('倍速')),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final v in const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
                  ChoiceChip(
                    label: Text('${v}x'),
                    selected: _rate == v,
                    onSelected: (_) {
                      _rate = v;
                      if (_player != null) unawaited(_player!.setRate(v));
                      Navigator.of(sheetContext).pop();
                      if (mounted) setState(() {});
                    },
                  ),
              ],
            ),
          ),
        ],
      );
    }

    if (_landscape) {
      final theme = playerTheme(context);
      showGeneralDialog<void>(
        context: context,
        barrierDismissible: true,
        barrierLabel: MaterialLocalizations.of(
          context,
        ).modalBarrierDismissLabel,
        barrierColor: const Color(0x4D000000),
        transitionDuration: const Duration(milliseconds: 260),
        pageBuilder: (dialogContext, _, _) => Theme(
          data: theme,
          child: Align(
            alignment: Alignment.centerRight,
            child: Material(
              color: theme.colorScheme.surfaceContainerLow.withValues(
                alpha: .94,
              ),
              child: SizedBox(
                width: 360,
                height: double.infinity,
                child: Padding(
                  padding: EdgeInsets.only(
                    right: MediaQuery.viewPaddingOf(dialogContext).right,
                    top: 8,
                  ),
                  child: body(dialogContext),
                ),
              ),
            ),
          ),
        ),
        transitionBuilder: (_, animation, _, child) => SlideTransition(
          position: Tween(
            begin: const Offset(1, 0),
            end: Offset.zero,
          ).animate(animation.drive(CurveTween(curve: Curves.easeOut))),
          child: child,
        ),
      );
    } else {
      showPlayerSheet(context, body, fitContent: true);
    }
  }

  void _speedSheet() =>
      setState(() => _popupPanel = _popupPanel == 'speed' ? null : 'speed');

  Widget _progress({double thumb = 6}) => ValueListenableBuilder<Duration>(
    valueListenable: _position,
    builder: (context, position, _) => ValueListenableBuilder<Duration>(
      valueListenable: _duration,
      builder: (context, duration, _) {
        // 对齐短剧进度条：细线3、主色粉点、无左右时间（竖屏）。
        final colors = Theme.of(context).colorScheme;
        final max = duration.inMilliseconds > 0
            ? duration.inMilliseconds.toDouble()
            : 1.0;
        return SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            padding: EdgeInsets.zero,
            activeTrackColor: colors.primary,
            thumbColor: colors.primary,
            inactiveTrackColor: Colors.white.withValues(alpha: .25),
            secondaryActiveTrackColor: Colors.white.withValues(alpha: .4),
            thumbShape: RoundSliderThumbShape(enabledThumbRadius: thumb),
            overlayShape: SliderComponentShape.noOverlay,
          ),
          child: ContainedSlider(
            slider: Slider(
              value: position.inMilliseconds.toDouble().clamp(0.0, max),
              max: max,
              semanticFormatterCallback: (value) =>
                  _fmt(Duration(milliseconds: value.round())),
              onChanged: _player == null || duration == Duration.zero
                  ? null
                  : (v) => unawaited(
                      _player!.seek(Duration(milliseconds: v.round())),
                    ),
            ),
          ),
        );
      },
    ),
  );

  /// 选集栏对齐短剧 _episodeStrip：白14% 深灰胶囊、左对齐
  /// 「选集 · 共 X 集」、右侧上箭头。
  Widget _episodeStrip() => Material(
    color: Colors.white.withValues(alpha: .14),
    borderRadius: BorderRadius.circular(12),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: _episodeSheet,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 12, 0),
        child: Row(
          spacing: 8,
          children: [
            const Icon(Icons.view_list_rounded, size: 18, color: Colors.white),
            Text(
              tr('选集'),
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
            Expanded(
              child: Text(
                tr('· {0}共 {1} 集', ['', _epCount]),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: .72),
                  fontSize: 14,
                ),
              ),
            ),
            const Icon(
              Icons.keyboard_arrow_up_rounded,
              size: 20,
              color: Colors.white,
            ),
          ],
        ),
      ),
    ),
  );

  void _showHint(String text) {
    _hintTimer?.cancel();
    setState(() => _hint = text);
    _hintTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _hint = '');
    });
  }

  void _wakeChrome() {
    _chromeTimer?.cancel();
    if (!_chrome && mounted) setState(() => _chrome = true);
    _chromeTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _playing.value && !_locked) {
        setState(() => _chrome = false);
      }
    });
  }

  void _seekBy(int seconds) {
    final player = _player;
    if (player == null) return;
    final dur = _duration.value;
    var target = _position.value + Duration(seconds: seconds);
    if (target < Duration.zero) target = Duration.zero;
    if (dur > Duration.zero && target > dur) target = dur;
    unawaited(player.seek(target));
    _showHint(seconds > 0 ? '+${seconds}s' : '${seconds}s');
  }

  Widget _tapSurface({required bool landscape}) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      final height = constraints.maxHeight;
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        // 单击显隐控件（300ms 等双击，照短剧横屏）；双击中间
        // 暂停/播放，双击左/右四分之一快退/快进10秒连击累加；
        // 长按2倍速松手恢复；横滑调进度（跨度≤120秒）；竖滑
        // 左亮度右音量。锁屏后手势禁用，只留解锁按钮。
        onTapUp: (details) {
          if (!landscape && _swipeOffset.value != 0) return;
          if (_locked) {
            setState(() => _chrome = true);
            return;
          }
          if (_player == null) return;
          final x = details.localPosition.dx;
          // 竖屏取消双击左右快进快退：任意位置双击暂停/播放；
          // 横屏保持双击左/右快退快进。
          final side = !landscape
              ? 0
              : x < width / 4
              ? -1
              : (x > width * 3 / 4 ? 1 : 0);
          if (_streak != 0) {
            if (side == _streak.sign) {
              _streak += side;
              _streakTimer?.cancel();
              _streakTimer = Timer(const Duration(milliseconds: 700), () {
                final steps = _streak;
                _streak = 0;
                if (steps != 0) _seekBy(steps * 10);
              });
              _showHint('${_streak * 10}s');
              return;
            }
            final steps = _streak;
            _streak = 0;
            _streakTimer?.cancel();
            if (steps != 0) _seekBy(steps * 10);
          }
          if (_tapTimer?.isActive ?? false) {
            _tapTimer!.cancel();
            if (side == 0) {
              // 暂停/播放只显示图标不显示文字（照短剧/旧版 APK）。
              unawaited(_player!.playOrPause());
              _wakeChrome();
            } else {
              _streak = side;
              _showHint('${side * 10}s');
              _streakTimer?.cancel();
              _streakTimer = Timer(const Duration(milliseconds: 700), () {
                final steps = _streak;
                _streak = 0;
                if (steps != 0) _seekBy(steps * 10);
              });
            }
            return;
          }
          _tapTimer = Timer(const Duration(milliseconds: 300), () {
            if (!mounted) return;
            if (_chrome) {
              _chromeTimer?.cancel();
              setState(() => _chrome = false);
            } else {
              _wakeChrome();
            }
          });
        },
        onLongPressStart: _locked || _player == null
            ? null
            : (_) {
                _holding = true;
                unawaited(_player!.setRate(2));
                _showHint(tr('2 倍速'));
              },
        onLongPressEnd: _locked || _player == null
            ? null
            : (_) {
                if (_holding) {
                  _holding = false;
                  unawaited(_player!.setRate(_rate));
                }
              },
        onHorizontalDragStart: _locked || _player == null
            ? null
            : (_) {
                _seekFrom = _position.value.inMilliseconds;
                _seekOffset = 0;
              },
        onHorizontalDragUpdate: _locked || _player == null
            ? null
            : (details) {
                final from = _seekFrom;
                if (from == null) return;
                final dur = _duration.value.inMilliseconds;
                final span = math.min(dur, 120000);
                _seekOffset = (_seekOffset + details.delta.dx / width * span)
                    .clamp(-from.toDouble(), (dur - from).toDouble());
                final target = Duration(
                  milliseconds: (from + _seekOffset).round(),
                );
                _showHint('${_fmt(target)} / ${_fmt(_duration.value)}');
              },
        onHorizontalDragEnd: _locked || _player == null
            ? null
            : (_) {
                final from = _seekFrom;
                _seekFrom = null;
                if (from != null) {
                  unawaited(
                    _player!.seek(
                      Duration(milliseconds: (from + _seekOffset).round()),
                    ),
                  );
                }
              },
        onVerticalDragStart: _locked
            ? null
            : (details) async {
                if (!landscape) {
                  // 竖屏上下滑切集（照短剧 PageView 跟手）：
                  // 上滑下一集、下滑上一集，替代亮度/音量竖滑。
                  // 与单击/双击暂停互斥：取消待触发的单击计时，
                  // 滑动中只显示集数大字，不显示暂停符号。
                  _tapTimer?.cancel();
                  _tapTimer = null;
                  _swipeAnim.stop();
                  _swipeDy = _swipeOffset.value;
                  return;
                }
                final brightness = details.localPosition.dx < width / 2;
                _levelBrightness = brightness;
                _levelValue = brightness
                    ? await AppDevice.brightness()
                    : await AppDevice.volume();
              },
        onVerticalDragUpdate: _locked
            ? null
            : (details) {
                if (!landscape) {
                  _swipeDy += details.delta.dy;
                  // 跟手位移；单集/到头方向阻尼回弹不误触。
                  final canNext = _epIndex + 1 < _epCount;
                  final canPrev = _epIndex > 0;
                  var dy = _swipeDy;
                  if ((dy < 0 && !canNext) || (dy > 0 && !canPrev)) {
                    dy *= .35;
                  }
                  _swipeOffset.value = dy.clamp(-height, height);
                  return;
                }
                final brightness = _levelBrightness;
                final value = _levelValue;
                if (brightness == null || value == null) return;
                final next = (value - details.delta.dy / height).clamp(
                  0.0,
                  1.0,
                );
                _levelValue = next;
                unawaited(
                  brightness
                      ? AppDevice.setBrightness(next)
                      : AppDevice.setVolume(next),
                );
                _showHint(
                  '${brightness ? tr('亮度') : tr('音量')} ${(next * 100).round()}%',
                );
              },
        onVerticalDragEnd: _locked
            ? null
            : (details) {
                if (!landscape) {
                  final dy = _swipeOffset.value;
                  final v = details.velocity.pixelsPerSecond.dy;
                  _swipeDy = 0;
                  // 照短剧 PageView 判定：位移过 18% 屏高或
                  // 速度过 600 切集，动画滑满整屏后原地切集；
                  // 否则回弹。单集/到头回弹不误触。
                  if ((dy < -height * .18 || v < -600) &&
                      _epIndex + 1 < _epCount) {
                    final next = _epIndex + 1;
                    _animateSwipe(
                      -height,
                      done: () {
                        _swipeOffset.value = 0;
                        _playEpisode(next);
                      },
                    );
                  } else if ((dy > height * .18 || v > 600) && _epIndex > 0) {
                    final prev = _epIndex - 1;
                    _animateSwipe(
                      height,
                      done: () {
                        _swipeOffset.value = 0;
                        _playEpisode(prev);
                      },
                    );
                  } else {
                    _animateSwipe(0);
                  }
                  return;
                }
                _levelBrightness = null;
                _levelValue = null;
              },
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 跟手层：当前画面随手指位移，相邻集封面页从
            // 上/下露出（照短剧 PageView 相邻页），只 Transform。
            ValueListenableBuilder<double>(
              valueListenable: _swipeOffset,
              builder: (_, dy, _) {
                if (landscape || dy == 0) return _playerSurface();
                final eps = _detail.episodes;
                final adj = dy < 0 ? _epIndex + 1 : _epIndex - 1;
                // 每页独立裁剪（照短剧 PageView 分页）：当前集与
                // 相邻集只在各自整屏页内绘制，位移拼接不重叠；
                // 相邻集封面同播放画面居中 16:9 横版带，不再
                // 整屏铺满压住当前画面与控件。
                return ClipRect(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (adj >= 0 && adj < eps.length)
                        Transform.translate(
                          offset: Offset(0, dy < 0 ? height + dy : dy - height),
                          child: ClipRect(
                            child: ColoredBox(
                              color: Colors.black,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  Center(
                                    child: AspectRatio(
                                      aspectRatio: 16 / 9,
                                      child: _AnimeCoverImage(
                                        eps[adj],
                                        landscape: true,
                                        cacheWidth: 800,
                                      ),
                                    ),
                                  ),
                                  // 照短剧切集提示：中间大字目标集数+转圈。
                                  Center(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          '${tr('第')} ${adj + 1} ${tr('集')}',
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 22,
                                            fontWeight: FontWeight.w800,
                                            shadows: [
                                              Shadow(
                                                color: Color(0x99000000),
                                                blurRadius: 6,
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(height: 16),
                                        const CircularProgressIndicator(
                                          color: Colors.white,
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      Transform.translate(
                        offset: Offset(0, dy),
                        child: ClipRect(child: _playerSurface()),
                      ),
                    ],
                  ),
                );
              },
            ),
            if (!_loading && _error == null)
              ValueListenableBuilder<double>(
                valueListenable: _swipeOffset,
                builder: (_, dy, _) => dy != 0
                    ? const SizedBox.shrink()
                    : ValueListenableBuilder<bool>(
                        valueListenable: _playing,
                        builder: (_, playing, _) => playing || !_chrome
                            ? const SizedBox.shrink()
                            : const Center(
                                child: Icon(
                                  Icons.play_circle_filled_rounded,
                                  color: Colors.white70,
                                  size: 64,
                                ),
                              ),
                      ),
              ),
            if (_hint.isNotEmpty && _swipeOffset.value == 0)
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: .72),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    _hint,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                  ),
                ),
              ),
          ],
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    // 对齐短剧播放页：深色主题+深色系统栏，竖屏/横屏布局
    // 常量照 portrait/landscape_player_page，画面原比例黑边。
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    _landscape = landscape;
    _syncSystemBars(landscape);
    // 用 viewPadding（系统栏真实占位）不用 padding：壳层
    // Scaffold 底部导航占位会注入 padding.bottom，把控件顶起
    // 一截导航高度、下面留大黑区域。短剧横屏同用 viewPadding。
    final pad = MediaQuery.viewPaddingOf(context);
    // 上下滑切集时控件层隐藏：顶栏/选集栏不与滑动中的
    // 当前集、相邻集和集数大字重叠，停稳后恢复。
    Widget chrome(Widget child) => ValueListenableBuilder<double>(
      valueListenable: _swipeOffset,
      builder: (_, dy, _) {
        final shown = _chrome && dy == 0;
        return AnimatedOpacity(
          opacity: shown ? 1 : 0,
          duration: const Duration(milliseconds: 180),
          child: IgnorePointer(ignoring: !shown, child: child),
        );
      },
    );
    Widget shade(double h, bool top) => IgnorePointer(
      child: Align(
        alignment: top ? Alignment.topCenter : Alignment.bottomCenter,
        child: SizedBox(
          height: h,
          width: double.infinity,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: top ? Alignment.topCenter : Alignment.bottomCenter,
                end: top ? Alignment.bottomCenter : Alignment.topCenter,
                colors: const [Color(0x99000000), Colors.transparent],
              ),
            ),
          ),
        ),
      ),
    );
    final Widget page;
    if (landscape) {
      final left = math.max(pad.left, 20.0);
      final right = math.max(pad.right, 20.0);
      final top = math.max(pad.top, 8.0);
      final bottom = math.max(pad.bottom, 8.0);
      page = PopScope(
        // 横屏系统返回/手势先退回竖屏播放，再返回退详情页。
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _back();
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            fit: StackFit.expand,
            children: [
              _tapSurface(landscape: true),
              chrome(
                Stack(
                  fit: StackFit.expand,
                  children: [
                    shade(110, true),
                    shade(150, false),
                    // 左侧中部锁屏（照短剧横屏）
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: EdgeInsets.only(left: left),
                        child: IconButton(
                          icon: Icon(
                            _locked
                                ? Icons.lock_rounded
                                : Icons.lock_open_rounded,
                            color: Colors.white,
                          ),
                          tooltip: tr('锁屏'),
                          onPressed: () => setState(() {
                            _locked = !_locked;
                            _chrome = !_locked;
                          }),
                        ),
                      ),
                    ),
                    Positioned(
                      top: top,
                      left: left,
                      right: right,
                      height: 56,
                      child: _topBar(landscape: true),
                    ),
                    Positioned(
                      left: left + 8,
                      right: right + 8,
                      bottom: bottom + 52,
                      height: 28,
                      child: _progress(thumb: 8),
                    ),
                    Positioned(
                      left: left,
                      right: right,
                      bottom: bottom,
                      height: 48,
                      child: Row(
                        children: [
                          ValueListenableBuilder<bool>(
                            valueListenable: _playing,
                            builder: (_, playing, _) => IconButton(
                              icon: Icon(
                                playing
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 30,
                              ),
                              style: IconButton.styleFrom(
                                fixedSize: const Size.square(44),
                                padding: EdgeInsets.zero,
                              ),
                              onPressed: _player == null
                                  ? null
                                  : () => unawaited(_player!.playOrPause()),
                            ),
                          ),
                          const SizedBox(width: 4),
                          ValueListenableBuilder<Duration>(
                            valueListenable: _position,
                            builder: (_, position, _) =>
                                ValueListenableBuilder<Duration>(
                                  valueListenable: _duration,
                                  builder: (_, duration, _) => Text(
                                    '${_fmt(position)} / ${_fmt(duration)}',
                                    maxLines: 1,
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: Colors.white.withValues(
                                        alpha: .86,
                                      ),
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                          ),
                          const SizedBox(width: 8),
                          IconButton(
                            icon: const Icon(
                              Icons.skip_previous_rounded,
                              color: Colors.white,
                              size: 28,
                            ),
                            tooltip: tr('上一集'),
                            style: IconButton.styleFrom(
                              fixedSize: const Size.square(44),
                              padding: EdgeInsets.zero,
                            ),
                            onPressed: _epIndex > 0
                                ? () => _playEpisode(_epIndex - 1)
                                : null,
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.skip_next_rounded,
                              color: Colors.white,
                              size: 28,
                            ),
                            tooltip: tr('下一集'),
                            style: IconButton.styleFrom(
                              fixedSize: const Size.square(44),
                              padding: EdgeInsets.zero,
                            ),
                            onPressed: _epIndex + 1 < _epCount
                                ? () => _playEpisode(_epIndex + 1)
                                : null,
                          ),
                          const Spacer(),
                          IconButton(
                            icon: const Icon(
                              Icons.playlist_play_rounded,
                              color: Colors.white,
                              size: 28,
                            ),
                            tooltip: tr('选集'),
                            style: IconButton.styleFrom(
                              fixedSize: const Size.square(44),
                              padding: EdgeInsets.zero,
                            ),
                            onPressed: _episodeSheet,
                          ),
                          CompositedTransformTarget(
                            link: _qualityLink,
                            child: TextButton(
                              onPressed: _qualitySheet,
                              style: TextButton.styleFrom(
                                fixedSize: const Size.fromHeight(40),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                foregroundColor: Colors.white,
                                textStyle: const TextStyle(fontSize: 14),
                              ),
                              child: Text(_quality),
                            ),
                          ),
                          CompositedTransformTarget(
                            link: _speedLink,
                            child: TextButton(
                              onPressed: _speedSheet,
                              style: TextButton.styleFrom(
                                fixedSize: const Size.fromHeight(40),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                foregroundColor: Colors.white,
                                textStyle: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              child: Text('${_rate}x'),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.picture_in_picture_alt_rounded,
                              color: Colors.white,
                            ),
                            tooltip: tr('小窗'),
                            style: IconButton.styleFrom(
                              fixedSize: const Size.square(44),
                              padding: EdgeInsets.zero,
                            ),
                            onPressed: () {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(tr('动漫暂不支持小窗'))),
                              );
                            },
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.fullscreen_exit_rounded,
                              color: Colors.white,
                            ),
                            tooltip: tr('退出全屏'),
                            style: IconButton.styleFrom(
                              fixedSize: const Size.square(44),
                              padding: EdgeInsets.zero,
                            ),
                            onPressed: _toggleOrientation,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              if (_popupPanel != null) ...[
                Positioned.fill(
                  child: GestureDetector(
                    onTap: () => setState(() => _popupPanel = null),
                    child: const ColoredBox(color: Colors.transparent),
                  ),
                ),
                Positioned(
                  left: 0,
                  top: 0,
                  child: CompositedTransformFollower(
                    link: _popupPanel == 'speed' ? _speedLink : _qualityLink,
                    showWhenUnlinked: false,
                    targetAnchor: Alignment.topCenter,
                    followerAnchor: Alignment.bottomCenter,
                    offset: const Offset(0, -6),
                    child: _animePopup(),
                  ),
                ),
              ],
              if (_locked && _chrome)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: EdgeInsets.only(left: left),
                    child: IconButton(
                      icon: const Icon(Icons.lock_rounded, color: Colors.white),
                      tooltip: tr('解锁'),
                      onPressed: () => setState(() {
                        _locked = false;
                        _chrome = true;
                      }),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    } else {
      page = PopScope(
        canPop: !_locked && !_exiting,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) {
            _exiting = true;
          } else if (_locked) {
            _exit();
          }
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            fit: StackFit.expand,
            children: [
              _tapSurface(landscape: false),
              chrome(
                Stack(
                  fit: StackFit.expand,
                  children: [
                    shade(130, true),
                    shade(220, false),
                    Positioned(
                      left: pad.left + 4,
                      right: pad.right + 12,
                      top: pad.top,
                      height: 56,
                      child: _topBar(landscape: false),
                    ),
                    Positioned(
                      left: pad.left + 16,
                      right: pad.right + 16,
                      bottom: pad.bottom + 60,
                      height: 32,
                      child: _progress(),
                    ),
                    Positioned(
                      left: pad.left + 16,
                      right: pad.right + 68,
                      bottom: pad.bottom + 16,
                      height: 44,
                      child: _episodeStrip(),
                    ),
                    Positioned(
                      right: pad.right + 16,
                      bottom: pad.bottom + 16,
                      width: 44,
                      height: 44,
                      child: IconButton(
                        onPressed: _toggleOrientation,
                        icon: const Icon(Icons.fullscreen_rounded),
                        color: Colors.white,
                        tooltip: tr('全屏'),
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.white.withValues(alpha: .14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_locked && _chrome)
                Positioned(
                  top: pad.top,
                  right: pad.right + 12,
                  child: IconButton(
                    icon: const Icon(Icons.lock_rounded, color: Colors.white),
                    tooltip: tr('解锁'),
                    style: IconButton.styleFrom(
                      fixedSize: const Size.square(48),
                      padding: EdgeInsets.zero,
                    ),
                    onPressed: () => setState(() {
                      _locked = false;
                      _chrome = true;
                    }),
                  ),
                ),
            ],
          ),
        ),
      );
    }
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: AppTheme.systemBars(Brightness.dark),
      child: Theme(data: playerTheme(context), child: page),
    );
  }
}

/// 横屏顶栏电量+时间（照短剧 _FullSystemStatus，AppDevice 电量）。
class _AnimeBatteryClock extends StatefulWidget {
  const _AnimeBatteryClock();
  @override
  State<_AnimeBatteryClock> createState() => _AnimeBatteryClockState();
}

class _AnimeBatteryClockState extends State<_AnimeBatteryClock> {
  Timer? _timer;
  ({int level, bool charging})? _battery;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    unawaited(_poll());
    _timer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() => _now = DateTime.now());
      unawaited(_poll());
    });
  }

  Future<void> _poll() async {
    final b = await AppDevice.battery();
    if (mounted && b != _battery) setState(() => _battery = b);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const levels = [
      Icons.battery_0_bar_rounded,
      Icons.battery_1_bar_rounded,
      Icons.battery_2_bar_rounded,
      Icons.battery_3_bar_rounded,
      Icons.battery_4_bar_rounded,
      Icons.battery_5_bar_rounded,
      Icons.battery_6_bar_rounded,
      Icons.battery_full_rounded,
    ];
    final battery = _battery;
    String two(int v) => v.toString().padLeft(2, '0');
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (battery != null) ...[
          Icon(
            battery.charging
                ? Icons.battery_charging_full_rounded
                : levels[(battery.level.clamp(0, 100) * 7 / 100).round()],
            size: 18,
            color: Colors.white,
          ),
          const SizedBox(width: 2),
          Text(
            '${battery.level.clamp(0, 100)}%',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(width: 12),
        ],
        Text(
          '${two(_now.hour)}:${two(_now.minute)}',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.w600,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

/// 动漫 ExoPlayer 渲染面：照短剧 player_video.dart _ExoVideo，
/// SurfaceView 平台视图优先、Texture 兜底。绝不能用 media_kit
/// Video widget/VideoController 渲染自定义 AndroidExoPlayer。
class _AnimeExoSurface extends StatelessWidget {
  const _AnimeExoSurface({super.key, required this.platform});
  final AndroidExoPlayer platform;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        platform.surfaceViewId,
        platform.textureId,
        platform.videoCrop,
      ]),
      builder: (context, _) {
        final surfaceViewId = platform.surfaceViewId.value;
        if (surfaceViewId != null) {
          return _AnimeExoSurfaceView(
            key: ValueKey(surfaceViewId),
            playerId: surfaceViewId,
          );
        }
        final textureId = platform.textureId.value;
        if (textureId == null) return const ColoredBox(color: Colors.black);
        return Texture(textureId: textureId, filterQuality: FilterQuality.low);
      },
    );
  }
}

class _AnimeExoSurfaceView extends StatelessWidget {
  const _AnimeExoSurfaceView({super.key, required this.playerId});
  static const _viewType = 'duanju/exo_surface_view';
  final int playerId;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: ExcludeFocus(
        child: PlatformViewLink(
          viewType: _viewType,
          surfaceFactory: (context, controller) => AndroidViewSurface(
            controller: controller as AndroidViewController,
            gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
            hitTestBehavior: PlatformViewHitTestBehavior.transparent,
          ),
          onCreatePlatformView: (params) {
            final controller = PlatformViewsService.initExpensiveAndroidView(
              id: params.id,
              viewType: _viewType,
              layoutDirection:
                  Directionality.maybeOf(context) ?? TextDirection.ltr,
              creationParams: <String, Object>{'playerId': playerId},
              creationParamsCodec: const StandardMessageCodec(),
              onFocus: () => params.onFocusChanged(true),
            );
            controller.addOnPlatformViewCreatedListener(
              params.onPlatformViewCreated,
            );
            unawaited(controller.create());
            return controller;
          },
        ),
      ),
    );
  }
}

/// 「我的-最近观看」漫画/动漫横排：各读自己的历史键，互不重叠。
/// 短剧最近观看仍走 store.history（MinePage 原有逻辑）。
class SectionRecentRow extends StatelessWidget {
  const SectionRecentRow({super.key, required this.store, required this.anime});
  final LocalStore store;
  final bool anime;

  List<Map<String, dynamic>> _items() {
    final raw = store.preferences.getString(
      anime ? 'anime_history' : 'manga_history',
    );
    if (raw == null || raw.isEmpty) return [];
    try {
      return (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
    } catch (_) {
      return [];
    }
  }

  bool _isFav(String id) {
    final raw = store.preferences.getString(
      anime ? 'anime_shelf' : 'manga_shelf',
    );
    if (raw == null || raw.isEmpty) return false;
    try {
      return (jsonDecode(raw) as List).any((e) => e['id'] == id);
    } catch (_) {
      return false;
    }
  }

  Future<void> _toggleFav(Map<String, dynamic> item) async {
    final key = anime ? 'anime_shelf' : 'manga_shelf';
    final raw = store.preferences.getString(key);
    var list = <Map<String, dynamic>>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      } catch (_) {}
    }
    list = _isFav(item['id'] as String)
        ? list.where((e) => e['id'] != item['id']).toList()
        : [item, ...list];
    await store.preferences.setString(key, jsonEncode(list));
  }

  void _open(BuildContext context, Map<String, dynamic> item) {
    if (anime) {
      final v = _AnimeVideo.fromJson(item);
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => _AnimePlayPage(
            store: store,
            video: v,
            isFavorite: (ep) => _isFav(ep.id),
            onToggleFavorite: (ep) => _toggleFav(ep.toJson()),
          ),
        ),
      );
    } else {
      final c = _Comic.fromJson(item);
      Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute<void>(
          builder: (_) => _ComicDetailPage(
            store: store,
            comic: c,
            onSearchTag: (_) {},
            isFavorite: () => _isFav(c.id),
            onToggleFavorite: () => _toggleFav(item),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items().take(20).toList();
    if (items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Text(tr(anime ? '还没有动漫观看记录' : '还没有漫画阅读记录')),
      );
    }
    if (anime &&
        items.any(
          (e) =>
              (_animeCoverRegistry[e['id']]?.$2 ?? '').isEmpty &&
              ((e['coverPortrait'] as String?) ?? '').isEmpty,
        )) {
      // 旧历史可能只存横图：从首页分组/分区/详情缓存合并真实竖图进注册表，
      // 竖版选竖图、横版选横图，与首页 coverFor 同一套（缓存键含横竖路径，分开缓存）。
      for (final g in _animeCachedGroups) {
        for (final v in g.$2) {
          _registerAnimeCovers(v);
        }
      }
      for (final list in _animeGroupPages.values) {
        for (final v in list) {
          _registerAnimeCovers(v);
        }
      }
      for (final d in _animeDetailCache.values) {
        for (final v in [...d.episodes, ...d.related]) {
          _registerAnimeCovers(v);
        }
      }
    }
    // 横竖跟随首页/收藏共用状态（不改互用现状）：竖版竖框竖图、横版横框横图。
    return ValueListenableBuilder<bool>(
      valueListenable: coverLandscapeFor(anime ? 'anime' : 'manga'),
      builder: (context, landscapeMode, _) {
        // 漫画封面永远竖版；横版切换只作用于动漫。
        final landscape = anime && landscapeMode;
        final width = landscape ? 168.0 : 100.0;
        final coverHeight = landscape ? width * 9 / 16 : 140.0;
        return SizedBox(
          height: coverHeight + 50,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            scrollCacheExtent: const ScrollCacheExtent.pixels(800),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: items.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, i) {
              final item = items[i];
              return RepaintBoundary(
                child: SizedBox(
                  width: width,
                  child: InkWell(
                    onTap: () => _open(context, item),
                    borderRadius: BorderRadius.circular(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(anime ? 8 : 14),
                          child: SizedBox(
                            width: width,
                            height: coverHeight,
                            child: anime
                                ? _AnimeCoverImage(
                                    _AnimeVideo.fromJson(item),
                                    landscape: landscape,
                                    cacheWidth: landscape ? 360 : 260,
                                  )
                                : _MangaCover(
                                    _rewriteAnimeCdnHost(
                                      item['cover'] as String,
                                    ),
                                    comicId: item['id'] as String,
                                  ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          item['title'] as String,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}
