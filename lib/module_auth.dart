import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 需要「浏览器验证」的模块：这些模块的抓取会撞 Cloudflare 挑战
/// （代码里判 `challenges.cloudflare.com` / `Just a moment` 后抛错），
/// 必须先在真实浏览器里过一次人机验证，把 cf_clearance 之类 Cookie
/// 交给内核，后续请求才走得通。名单来自模块包全量扫描。
const cloudflareVerifySources = <String>{
  'kkys',
  'ddys',
  'ikanbot',
  'av123',
  '17rip',
  'tx634',
  '7mmtv',
  'bl911',
  'cam4',
  'camwhoresbay',
  'cosplaytele',
  'eroasmr',
  'gelbooru',
  'gimy',
  'gravurelab',
  'hanimetv',
  'hentaihaven',
  'hqporner',
  'jable',
  'komikindo',
  'koreanbj',
  'manga18fx',
  'mangabz',
  'mycomic',
  'pixibb',
  'popkontv',
  'pornpics',
  'pornhub',
  'redtube',
  'sooplive',
  'sooprec',
  'spankbang',
  'thumbzilla',
  'tubesafari',
  'xnxx',
  'xojav',
  'xvideos',
  'xlovecam',
  'youporn',
  'ixxx',
  'xhamster',
  'thdh',
  'rouvideo',
  'huadu',
  '69shuba',
  'porn91',
  'sehuatang',
  'missav',
  'supjav-cookie',
  'alicesw',
  'jmcomic',
  'wenku8',
  'mao51',
};

/// 内嵌浏览器用的 UA：跟模块抓取用的桌面 Chrome 保持一致，
/// cf_clearance 和 UA 是绑定的，UA 不一致等于白过验证。
const browserVerifyUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/// 内嵌验证浏览器用的 UA：真实的 iPhone Safari。
///
/// 之前在 WKWebView 里塞的是上面那串 Windows Chrome，身份对不上——引擎、
/// 字体、WebGL、TLS 全是 iOS Safari 的，UA 却说自己是桌面 Chrome。带
/// Cloudflare 的站点（MissAV、SupJAV 这类）一眼认出来就不给页面，表现就是
/// 一直白屏；不带挑战的站点（Jable）才碰巧能进。这里换成和实际引擎一致的
/// 移动 Safari，挑战页才会正常弹出。
const browserVerifyMobileUserAgent =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 '
    'Mobile/15E148 Safari/604.1';

/// 单条认证记录：什么时候登录过、什么时候验证过。
class ModuleAuthRecord {
  const ModuleAuthRecord({this.loginAt, this.verifyAt});

  final DateTime? loginAt;
  final DateTime? verifyAt;

  DateTime? latest(ModuleAuthKind kind) =>
      kind == ModuleAuthKind.login ? loginAt : verifyAt;

  Map<String, Object?> toJson() => {
    if (loginAt != null) 'login': loginAt!.millisecondsSinceEpoch,
    if (verifyAt != null) 'verify': verifyAt!.millisecondsSinceEpoch,
  };

  static ModuleAuthRecord fromJson(Map<String, Object?> json) {
    DateTime? at(Object? value) =>
        value is int && value > 0
        ? DateTime.fromMillisecondsSinceEpoch(value)
        : null;
    return ModuleAuthRecord(
      loginAt: at(json['login']),
      verifyAt: at(json['verify']),
    );
  }
}

enum ModuleAuthKind { login, verify }

/// 登录/验证状态与浏览器 Cookie 都存本机，Cookie 同步给内核使用。
class ModuleAuthStore {
  ModuleAuthStore._(
    this._preferences,
    this._records,
    this._cookies,
    this._userAgents,
  );

  static const _recordsKey = 'moduleAuth.records';
  static const _cookiesKey = 'moduleAuth.cookies';
  static const _userAgentsKey = 'moduleAuth.userAgents';
  static const _autoVerifyKey = 'moduleAuth.autoVerify';

  final SharedPreferences _preferences;
  Map<String, ModuleAuthRecord> _records;
  Map<String, String> _cookies;
  Map<String, String> _userAgents;

  static Future<ModuleAuthStore> open() async {
    final preferences = await SharedPreferences.getInstance();
    return ModuleAuthStore._(
      preferences,
      _parseRecords(preferences.getString(_recordsKey) ?? ''),
      _parseCookies(preferences.getString(_cookiesKey) ?? ''),
      _parseCookies(preferences.getString(_userAgentsKey) ?? ''),
    );
  }

  static Map<String, ModuleAuthRecord> _parseRecords(String raw) {
    final records = <String, ModuleAuthRecord>{};
    if (raw.isEmpty) return records;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          final value = entry.value;
          if (value is Map) {
            records['${entry.key}'] = ModuleAuthRecord.fromJson(
              value.map((k, v) => MapEntry('$k', v)),
            );
          }
        }
      }
    } catch (_) {
      // 数据坏了就当没有，不影响重新登录/验证。
    }
    return records;
  }

  static Map<String, String> _parseCookies(String raw) {
    final cookies = <String, String>{};
    if (raw.isEmpty) return cookies;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          final value = entry.value;
          if (value is String && value.isNotEmpty) {
            cookies['${entry.key}'] = value;
          }
        }
      }
    } catch (_) {}
    return cookies;
  }

  bool get backgroundAutoVerify =>
      _preferences.getBool(_autoVerifyKey) ?? true;

  Future<void> setBackgroundAutoVerify(bool enabled) async {
    await _preferences.setBool(_autoVerifyKey, enabled);
  }

  ModuleAuthRecord recordOf(String source) =>
      _records[source] ?? const ModuleAuthRecord();

  DateTime? latest(String source, ModuleAuthKind kind) =>
      recordOf(source).latest(kind);

  Map<String, String> get cookies => Map.unmodifiable(_cookies);

  String cookieFor(String host) => _cookies[host] ?? '';

  /// Cookie 串里是否拿到了 Cloudflare 的过关凭证 cf_clearance。
  /// 只回收了普通会话 Cookie 不算过了人机验证，不能据此标「已验证」，
  /// 否则界面显示已验证、播放页照样被挡，就是假阳性。
  static bool hasCfClearance(String cookie) {
    if (cookie.trim().isEmpty) return false;
    for (final part in cookie.split(';')) {
      final name = part.trim().split('=').first.trim().toLowerCase();
      if (name == 'cf_clearance') return true;
    }
    return false;
  }

  Future<void> mark(String source, ModuleAuthKind kind, {DateTime? at}) async {
    final stamp = at ?? DateTime.now();
    final current = recordOf(source);
    final next = ModuleAuthRecord(
      loginAt: kind == ModuleAuthKind.login ? stamp : current.loginAt,
      verifyAt: kind == ModuleAuthKind.verify ? stamp : current.verifyAt,
    );
    _records[source] = next;
    await _preferences.setString(
      _recordsKey,
      jsonEncode(_records.map((key, value) => MapEntry(key, value.toJson()))),
    );
  }

  Future<void> forget(String source) async {
    _records.remove(source);
    await _preferences.setString(
      _recordsKey,
      jsonEncode(_records.map((key, value) => MapEntry(key, value.toJson()))),
    );
  }

  /// 存下某个域名的 Cookie，登录和验证都用这条通路。
  Future<void> saveCookies(Map<String, String> values) async {
    values.forEach((host, cookie) {
      final key = _normalizeHost(host);
      final value = cookie.trim();
      if (key.isEmpty || value.isEmpty) return;
      _cookies[key] = value;
    });
    await _preferences.setString(_cookiesKey, jsonEncode(_cookies));
  }

  /// 记住验证/登录时内嵌浏览器用的 UA。
  ///
  /// cf_clearance 这类 Cookie 是跟 UA 绑定的，模块请求换一套 UA 就失效，
  /// 表现成「验证页显示已验证、播放页还让去验证」。
  Future<void> saveUserAgents(Map<String, String> values) async {
    values.forEach((host, ua) {
      final key = _normalizeHost(host);
      final value = ua.trim();
      if (key.isEmpty || value.isEmpty) return;
      _userAgents[key] = value;
    });
    await _preferences.setString(_userAgentsKey, jsonEncode(_userAgents));
  }

  Map<String, String> get userAgents => Map.unmodifiable(_userAgents);

  static const _verifyNeededKey = 'moduleAuth.verifyNeeded';

  /// 播放/详情页一旦发现「这个模块要过验证」就留一笔。
  /// 「登录与验证」页据此把它直接列出来，不用用户自己翻「显示全部已装模块」。
  static Future<void> noteVerifyNeeded(String source) async {
    final id = source.trim();
    if (id.isEmpty) return;
    final preferences = await SharedPreferences.getInstance();
    final entries = _parseCookies(preferences.getString(_verifyNeededKey) ?? '');
    entries[id] = '${DateTime.now().millisecondsSinceEpoch}';
    final sorted = entries.entries.toList()
      ..sort((a, b) {
        final left = int.tryParse(a.value) ?? 0;
        final right = int.tryParse(b.value) ?? 0;
        return right.compareTo(left);
      });
    final trimmed = <String, String>{};
    for (final entry in sorted.take(60)) {
      trimmed[entry.key] = entry.value;
    }
    await preferences.setString(_verifyNeededKey, jsonEncode(trimmed));
  }

  /// 运行时记下来的「需要验证」模块 id，最近的在最前。
  static Future<List<String>> verifyNeededSources() async {
    final preferences = await SharedPreferences.getInstance();
    final entries = _parseCookies(preferences.getString(_verifyNeededKey) ?? '');
    final sorted = entries.entries.toList()
      ..sort((a, b) {
        final left = int.tryParse(a.value) ?? 0;
        final right = int.tryParse(b.value) ?? 0;
        return right.compareTo(left);
      });
    return [for (final entry in sorted) entry.key];
  }

  Future<void> clearCookies() async {
    _cookies = {};
    await _preferences.remove(_cookiesKey);
  }

  /// 归一成小写主机名，和内核那边的匹配规则一致。
  static String _normalizeHost(String raw) {
    var host = raw.trim().toLowerCase();
    if (host.contains('://')) {
      final parsed = Uri.tryParse(host);
      if (parsed != null && parsed.host.isNotEmpty) host = parsed.host;
    }
    final cut = host.indexOf(RegExp(r'[/?#]'));
    if (cut >= 0) host = host.substring(0, cut);
    if (host.contains(':')) host = host.split(':').first;
    return host.replaceAll(RegExp(r'^\.+|\.+$'), '');
  }

  static String normalizeHost(String raw) => _normalizeHost(raw);
}

/// 相对时间：截图里那种「6 分钟前」「2 日前」。
String relativeTimeText(DateTime at, {DateTime? now}) {
  final current = now ?? DateTime.now();
  final diff = current.difference(at);
  if (diff.inSeconds < 60) return '刚刚';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
  if (diff.inHours < 24) return '${diff.inHours} 小时前';
  if (diff.inDays < 30) return '${diff.inDays} 日前';
  return '${(diff.inDays / 30).floor()} 个月前';
}