import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

/// Hopeapp 账号同步：和原版同一套服务端（https://sync.happyav.eu.org）。
///
/// 服务端有两道前置检查：
/// 1. 版本闸门：请求头必须带 `X-Hopeapp-Build`，低于 minBuild 一律
///    返回 426 `{"error":"update required"}`；
/// 2. 鉴权：除登录/注册外都要 `Authorization: Bearer <token>`。
/// 字段名按原版抓包的兼容写法解析，token 走 `token` / `accessToken` 任一个。
const hopeSyncBaseUrl = 'https://sync.happyav.eu.org';

/// 原版 1.1.0+216 上报的 build 号，服务端按它放行。
const hopeSyncBuildNumber = 216;

class HopeAccountException implements Exception {
  HopeAccountException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 账号权益：赞助状态、试用剩余天数、上次同步时间与同步条目数。
class HopeEntitlements {
  const HopeEntitlements({
    this.sponsored = false,
    this.trialDaysLeft,
    this.syncCounts = const {},
    this.lastSyncAt,
  });

  final bool sponsored;

  /// 试用剩余天数；null 表示服务端没给（已开通赞助时通常为 null）。
  final int? trialDaysLeft;
  final Map<String, int> syncCounts;
  final DateTime? lastSyncAt;

  bool get expired =>
      !sponsored && trialDaysLeft != null && trialDaysLeft! <= 0;

  String get sponsorLabel => sponsored ? '已赞助' : '未赞助';

  static const empty = HopeEntitlements();
}

/// 登录后的账号档案（token + 用户名 + 权益）。
class HopeAccount {
  const HopeAccount({
    required this.username,
    required this.token,
    this.entitlements = HopeEntitlements.empty,
  });

  final String username;
  final String token;
  final HopeEntitlements entitlements;

  HopeAccount copyWith({
    String? username,
    String? token,
    HopeEntitlements? entitlements,
  }) => HopeAccount(
    username: username ?? this.username,
    token: token ?? this.token,
    entitlements: entitlements ?? this.entitlements,
  );
}

/// 账号与权益都落在本机 SharedPreferences，不参与其它同步。
class HopeAccountStore {
  static const _tokenKey = 'hope.account.token';
  static const _userKey = 'hope.account.username';
  static const _sponsorKey = 'hope.account.sponsored';
  static const _daysKey = 'hope.account.trialDays';
  static const _lastSyncKey = 'hope.account.lastSync';
  static const _countsKey = 'hope.account.counts';

  HopeAccountStore._(this._preferences);

  final SharedPreferences _preferences;
  bool _loaded = false;

  static Future<HopeAccountStore> open() async {
    final preferences = await SharedPreferences.getInstance();
    return HopeAccountStore._(preferences).._loaded = true;
  }

  bool get loaded => _loaded;

  String get token => _preferences.getString(_tokenKey) ?? '';
  String get username => _preferences.getString(_userKey) ?? '';

  bool get signedIn => token.isNotEmpty;

  HopeEntitlements get entitlements {
    final raw = _preferences.getString(_countsKey) ?? '';
    final counts = <String, int>{};
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            final value = entry.value;
            if (value is int) counts['${entry.key}'] = value;
          }
        }
      } catch (_) {
        // 解析失败按空处理，不影响登录状态。
      }
    }
    final stamp = _preferences.getInt(_lastSyncKey) ?? 0;
    return HopeEntitlements(
      sponsored: _preferences.getBool(_sponsorKey) ?? false,
      trialDaysLeft: _preferences.getInt(_daysKey),
      syncCounts: counts,
      lastSyncAt: stamp > 0
          ? DateTime.fromMillisecondsSinceEpoch(stamp)
          : null,
    );
  }

  HopeAccount? get account {
    if (!signedIn) return null;
    return HopeAccount(
      username: username,
      token: token,
      entitlements: entitlements,
    );
  }

  Future<void> saveAccount({
    required String username,
    required String token,
    HopeEntitlements? entitlements,
  }) async {
    await _preferences.setString(_userKey, username);
    await _preferences.setString(_tokenKey, token);
    if (entitlements != null) await saveEntitlements(entitlements);
  }

  Future<void> saveEntitlements(HopeEntitlements value) async {
    await _preferences.setBool(_sponsorKey, value.sponsored);
    final days = value.trialDaysLeft;
    if (days == null) {
      await _preferences.remove(_daysKey);
    } else {
      await _preferences.setInt(_daysKey, days);
    }
    if (value.lastSyncAt != null) {
      await _preferences.setInt(
        _lastSyncKey,
        value.lastSyncAt!.millisecondsSinceEpoch,
      );
    }
    await _preferences.setString(_countsKey, jsonEncode(value.syncCounts));
  }

  /// 登出：只清账号和 token，本机资料（追剧、历史、设置、模块）都保留。
  Future<void> signOut() async {
    await _preferences.remove(_tokenKey);
    await _preferences.remove(_userKey);
    await _preferences.remove(_sponsorKey);
    await _preferences.remove(_daysKey);
    await _preferences.remove(_lastSyncKey);
    await _preferences.remove(_countsKey);
  }
}

/// 服务端 HTTP 客户端。
class HopeAccountClient {
  HopeAccountClient({this.timeout = const Duration(seconds: 20)});

  final Duration timeout;

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, Object?> body, {
    String token = '',
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client.postUrl(Uri.parse('$hopeSyncBaseUrl$path'));
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      request.headers.set('X-Hopeapp-Build', '$hopeSyncBuildNumber');
      request.headers.set('Accept', 'application/json');
      if (token.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      request.add(utf8.encode(jsonEncode(body)));
      final response = await request.close().timeout(timeout);
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      final decoded = _decode(text);
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return decoded;
      }
      throw HopeAccountException(_reason(response.statusCode, decoded));
    } on HopeAccountException {
      rethrow;
    } on SocketException {
      throw HopeAccountException('连不上同步服务器，请检查网络后重试');
    } on TimeoutException {
      throw HopeAccountException('连不上同步服务器，请检查网络后重试');
    } on TlsException {
      throw HopeAccountException('连不上同步服务器，请检查网络后重试');
    } on HttpException {
      throw HopeAccountException('连不上同步服务器，请检查网络后重试');
    } on FormatException {
      throw HopeAccountException('同步服务器返回了无法解析的内容');
    } finally {
      client.close(force: true);
    }
  }

  Map<String, dynamic> _decode(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return decoded.map((k, v) => MapEntry('$k', v));
      return <String, dynamic>{'data': decoded};
    } on FormatException {
      return <String, dynamic>{'raw': trimmed};
    }
  }

  /// 把服务端英文错误换成原版的中文提示（原文取自原版字符串表）。
  String _reason(int status, Map<String, dynamic> body) {
    final raw = '${body['error'] ?? body['message'] ?? ''}'.trim();
    final lower = raw.toLowerCase();
    if (lower.contains('update required')) {
      return '需要更新 Hopeapp 至最新版本先可以继续同步';
    }
    if (status == 401) {
      if (lower.contains('invalid username or password')) {
        return '请检查用户名同密码';
      }
      return '已失效，请重新登录';
    }
    if (lower.contains('username and password required')) {
      return '请输入用户名和密码';
    }
    if (lower.contains('invalid username')) {
      return '用户名需 3 到 32 位，只能用小写字母、数字、下划线、点和减号';
    }
    if (lower.contains('password must be at least')) {
      return '至少 8 位，包含大小写字母及数字';
    }
    if (lower.contains('username already') || lower.contains('exists')) {
      return '用户名已被使用';
    }
    if (lower.contains('invalid code') || lower.contains('invalid redeem')) {
      return '赞助码无效或已被使用';
    }
    if (lower.contains('device limit')) {
      return '已达装置上限（最多 5 部装置），请联系管理员移除旧装置后再登录';
    }
    if (raw.isNotEmpty) return raw;
    return '请求失败：HTTP $status';
  }

  /// 登录：POST /login {username, password}
  Future<HopeAccount> login({
    required String username,
    required String password,
  }) async {
    final body = await _post('/login', {
      'username': username,
      'password': password,
    });
    final token = _pickString(body, const ['token', 'accessToken', 'access_token']);
    if (token.isEmpty) {
      throw HopeAccountException('登录返回里没有 token，请稍后重试');
    }
    final name = _pickString(body, const ['username', 'user']).ifEmpty(username);
    final entitlements = _entitlementsOf(body) ?? await _entitlementsVia(token);
    return HopeAccount(username: name, token: token, entitlements: entitlements);
  }

  /// 注册：POST /register {username, password}
  Future<void> register({
    required String username,
    required String password,
  }) async {
    await _post('/register', {'username': username, 'password': password});
  }

  /// 兑换赞助码：POST /redeem {code}
  Future<HopeEntitlements> redeem({
    required String token,
    required String code,
  }) async {
    final body = await _post('/redeem', {'code': code}, token: token);
    return _entitlementsOf(body) ?? await _entitlementsVia(token);
  }

  /// 查权益：POST /entitlements
  Future<HopeEntitlements> _entitlementsVia(String token) async {
    final body = await _post('/entitlements', const {}, token: token);
    return _entitlementsOf(body) ?? HopeEntitlements.empty;
  }

  /// 查询当前权益（带 token）。
  Future<HopeEntitlements> entitlements(String token) =>
      _entitlementsVia(token);

  /// 上传同步：POST /sync
  Future<void> sync({
    required String token,
    Map<String, int> counts = const {},
  }) async {
    await _post('/sync', {'counts': counts}, token: token);
  }

  String _pickString(Map<String, dynamic> body, List<String> keys) {
    for (final key in keys) {
      final value = body[key];
      if (value is String && value.isNotEmpty) return value;
    }
    final user = body['user'];
    if (user is Map) {
      for (final key in keys) {
        final value = user[key];
        if (value is String && value.isNotEmpty) return value;
      }
    }
    return '';
  }

  /// 权益解析：原版字段名不确定，这里按常见写法逐个试。
  HopeEntitlements? _entitlementsOf(Map<String, dynamic> body) {
    Map<String, dynamic>? source;
    for (final key in const [
      'entitlements',
      'entitlement',
      'account',
      'user',
      'data',
    ]) {
      final value = body[key];
      if (value is Map) {
        source = value.map((k, v) => MapEntry('$k', v));
        break;
      }
    }
    final map = source ?? body;
    final sponsored = _truthy(
      map['sponsored'] ??
          map['isSponsored'] ??
          map['is_sponsored'] ??
          map['vip'] ??
          map['isVip'] ??
          map['entitled'] ??
          map['paid'],
    );
    var days = _intOf(
      map['trialDaysLeft'] ??
          map['trial_days_left'] ??
          map['daysLeft'] ??
          map['days_left'] ??
          map['trialRemain'] ??
          map['remainDays'] ??
          map['trialLeft'],
    );
    if (days == null) {
      final end = _dateOf(
        map['trialEndsAt'] ??
            map['trial_ends_at'] ??
            map['trialEnd'] ??
            map['expiresAt'] ??
            map['expireAt'],
      );
      if (end != null) days = end.difference(DateTime.now()).inDays;
    }
    final counts = <String, int>{};
    final rawCounts = map['counts'] ?? map['syncCounts'] ?? body['counts'];
    if (rawCounts is Map) {
      for (final entry in rawCounts.entries) {
        final value = entry.value;
        if (value is int) counts['${entry.key}'] = value;
      }
    }
    final last = _dateOf(map['lastSyncAt'] ?? map['last_sync_at']);
    if (sponsored == false && days == null && counts.isEmpty && last == null) {
      return null;
    }
    return HopeEntitlements(
      sponsored: sponsored,
      trialDaysLeft: days,
      syncCounts: counts,
      lastSyncAt: last,
    );
  }

  bool _truthy(Object? value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final lower = value.toLowerCase();
      return lower == 'true' || lower == 'yes' || lower == '1' || lower == 'sponsored';
    }
    return false;
  }

  int? _intOf(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  DateTime? _dateOf(Object? value) {
    if (value is String && value.isNotEmpty) {
      return DateTime.tryParse(value.replaceFirst(' ', 'T'));
    }
    if (value is int) {
      if (value > 1000000000000) {
        return DateTime.fromMillisecondsSinceEpoch(value);
      }
      return DateTime.fromMillisecondsSinceEpoch(value * 1000);
    }
    return null;
  }
}

extension _StringFallback on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}