import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'diary_service.dart';

/// 崩溃上报：本机先落盘，下次启动静默上报。
///
/// 只报最小信息：应用版本、平台、错误类型、脱敏后的堆栈前若干行、时间。
/// 不报账号、观看记录、设备标识与本地路径。
/// 是否上报由远端配置（docs/crash.json 随下载页发布）与设置页开关共同决定，
/// 任一关闭都不发；GitHub 凭据只保存在中转服务里，客户端只 POST 摘要。
abstract final class CrashReporter {
  static const _configUrl =
      'https://jiaguoliang2022.github.io/guoapp/crash.json';
  static const _maxPending = 5;
  static const _maxStackLines = 30;
  static const _dedupeWindow = Duration(hours: 24);

  /// 由 main 在拿到设备信息后填入，早期崩溃可能为空。
  static String version = '';

  static Directory? _dir;
  static final _buffered = <Map<String, Object?>>[];
  static bool _installed = false;

  /// 设置页开关的即时镜像。启动早期（还没读到设置）默认开，
  /// 读到后由 flush/setEnabled 对齐；关时停记并清待报。
  static bool _enabled = true;

  static void setEnabled(bool enabled) {
    _enabled = enabled;
    if (enabled) return;
    _buffered.clear();
    unawaited(() async {
      await _resolveDir();
      final dir = _dir;
      if (dir == null) return;
      for (final file in _pendingFiles(dir)) {
        try {
          file.deleteSync();
        } catch (_) {}
      }
    }());
  }

  /// 在 runApp 之前调用。捕获框架错误与未处理异步错误，落盘后不打扰用户。
  static void install() {
    if (_installed) return;
    _installed = true;
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      record(details.exception, details.stack, source: 'flutter');
      previous?.call(details);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      record(error, stack, source: 'platform');
      return true;
    };
    unawaited(_resolveDir());
  }

  static Future<void> _resolveDir() async {
    try {
      final support = await getApplicationSupportDirectory();
      _dir = Directory(path.join(support.path, 'crash'));
      await _dir!.create(recursive: true);
      for (final payload in _buffered) {
        _write(payload);
      }
      _buffered.clear();
    } catch (error) {
      debugPrint('[CrashReporter] 崩溃记录目录准备失败：$error');
    }
  }

  /// 记录一次崩溃。同步落盘（目录未就绪时先缓冲），失败只打日志不打扰用户。
  static void record(Object error, StackTrace? stack, {String source = ''}) {
    if (!_enabled) return;
    try {
      final type = error.runtimeType.toString();
      final message = _scrub(error.toString());
      final frames = _scrub(
        (stack?.toString() ?? '').split('\n').take(_maxStackLines).join('\n'),
      );
      final payload = <String, Object?>{
        'version': version,
        'platform': Platform.operatingSystem,
        'osVersion': _scrub(Platform.operatingSystemVersion),
        'source': source,
        'type': type,
        'message': message.length > 500 ? message.substring(0, 500) : message,
        'stack': frames,
        'fingerprint': _fingerprint(type, frames),
        'time': DateTime.now().toUtc().toIso8601String(),
      };
      // 崩溃同时并进可复制的全局日记，避免只留在独立 crash 目录看不到。
      final stackHead = (stack?.toString() ?? '').split('\n').first.trim();
      DiaryService.add('[Crash] $source · $type: $message'
          '${stackHead.isEmpty ? '' : '｜$stackHead'}');
      if (_dir == null) {
        if (_buffered.length < _maxPending) _buffered.add(payload);
        unawaited(_resolveDir());
        return;
      }
      _write(payload);
    } catch (_) {}
  }

  static void _write(Map<String, Object?> payload) {
    final dir = _dir;
    if (dir == null) return;
    try {
      dir.createSync(recursive: true);
      final fingerprint = payload['fingerprint'] as String? ?? '';
      final pending = _pendingFiles(dir);
      // 同指纹已有待报记录时不重复落盘。
      for (final file in pending) {
        if (path.basename(file.path).contains(fingerprint.substring(0, 12))) {
          return;
        }
      }
      final stamp = DateTime.now().millisecondsSinceEpoch;
      File(
        path.join(
          dir.path,
          'pending-$stamp-${fingerprint.substring(0, 12)}.json',
        ),
      ).writeAsStringSync(jsonEncode(payload));
      final files = _pendingFiles(dir);
      for (final extra in files.skip(_maxPending)) {
        extra.deleteSync();
      }
    } catch (error) {
      debugPrint('[CrashReporter] 崩溃记录落盘失败：$error');
    }
  }

  static List<File> _pendingFiles(Directory dir) {
    if (!dir.existsSync()) return const [];
    final files =
        dir
            .listSync()
            .whereType<File>()
            .where((file) => path.basename(file.path).startsWith('pending-'))
            .toList()
          ..sort(
            (a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()),
          );
    return files;
  }

  /// 启动后调用：拉远端配置，允许时上报待报记录。
  ///
  /// [userEnabled] 为设置页开关。远端配置拉取失败时用上次缓存的配置；
  /// 从未成功拉取过则不上报（宁可不报，不可误报）。
  static Future<void> flush({required bool userEnabled}) async {
    // 先对齐开关：关时清掉待报（含启动早期误记的），不留到日后补报。
    setEnabled(userEnabled);
    try {
      if (!userEnabled) return;
      await _resolveDir();
      final dir = _dir;
      if (dir == null) return;
      final pending = _pendingFiles(dir);
      if (pending.isEmpty) return;
      final config = await _loadConfig(dir);
      if (config == null || config['enabled'] != true) return;
      final endpoint = config['endpoint'];
      if (endpoint is! String || endpoint.isEmpty) return;
      final key = config['key'] is String ? config['key'] as String : '';
      final maxPerLaunch = switch (config['maxPerLaunch']) {
        final int value when value > 0 => value,
        _ => 2,
      };
      final ledger = _readLedger(dir);
      var sent = 0;
      for (final file in pending.reversed) {
        if (sent >= maxPerLaunch) break;
        Map<String, Object?> payload;
        try {
          payload = Map<String, Object?>.from(
            jsonDecode(file.readAsStringSync()) as Map,
          );
        } catch (_) {
          file.deleteSync();
          continue;
        }
        final fingerprint = payload['fingerprint'] as String? ?? '';
        final last = ledger[fingerprint];
        if (last != null &&
            DateTime.now().millisecondsSinceEpoch - last <
                _dedupeWindow.inMilliseconds) {
          file.deleteSync();
          continue;
        }
        if (await _post(endpoint, key, payload)) {
          ledger[fingerprint] = DateTime.now().millisecondsSinceEpoch;
          file.deleteSync();
          sent++;
        }
      }
      _writeLedger(dir, ledger);
    } catch (_) {}
  }

  static Future<Map<String, Object?>?> _loadConfig(Directory dir) async {
    final cacheFile = File(path.join(dir.path, 'config-cache.json'));
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 5);
      try {
        final request = await client
            .getUrl(Uri.parse(_configUrl))
            .timeout(const Duration(seconds: 5));
        final response = await request.close().timeout(
          const Duration(seconds: 5),
        );
        if (response.statusCode != 200) throw const HttpException('config');
        final body = await response
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 5));
        final config = Map<String, Object?>.from(jsonDecode(body) as Map);
        cacheFile.writeAsStringSync(body);
        return config;
      } finally {
        client.close(force: true);
      }
    } catch (_) {
      try {
        if (cacheFile.existsSync()) {
          return Map<String, Object?>.from(
            jsonDecode(cacheFile.readAsStringSync()) as Map,
          );
        }
      } catch (_) {}
      return null;
    }
  }

  static Future<bool> _post(
    String endpoint,
    String key,
    Map<String, Object?> payload,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client
          .postUrl(Uri.parse(endpoint))
          .timeout(const Duration(seconds: 10));
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({
          'key': key,
          'title': _issueTitle(payload),
          'body': _issueBody(payload),
          'fingerprint': payload['fingerprint'],
          'version': payload['version'],
          'platform': payload['platform'],
        }),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      await response.drain<void>();
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static String _issueTitle(Map<String, Object?> payload) {
    final version = payload['version'] as String? ?? '';
    final type = payload['type'] as String? ?? 'Error';
    return '[崩溃] $type · ${payload['platform']} ${version.isEmpty ? '' : 'v$version'}'
        .trim();
  }

  static String _issueBody(Map<String, Object?> payload) =>
      '''
- 版本：${payload['version']}
- 平台：${payload['platform']}（${payload['osVersion']}）
- 来源：${payload['source']}
- 类型：${payload['type']}
- 指纹：`${payload['fingerprint']}`
- 时间：${payload['time']}

${payload['message']}

```
${payload['stack']}
```
''';

  static Map<String, int> _readLedger(Directory dir) {
    try {
      final file = File(path.join(dir.path, 'reported.json'));
      if (!file.existsSync()) return {};
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return {};
      return {
        for (final entry in decoded.entries)
          if (entry.value is int) entry.key.toString(): entry.value as int,
      };
    } catch (_) {
      return {};
    }
  }

  static void _writeLedger(Directory dir, Map<String, int> ledger) {
    try {
      final cutoff =
          DateTime.now().millisecondsSinceEpoch - _dedupeWindow.inMilliseconds;
      ledger.removeWhere((_, time) => time < cutoff);
      File(path.join(dir.path, 'reported.json'))
          .writeAsStringSync(jsonEncode(ledger));
    } catch (error) {
      debugPrint('[CrashReporter] 已报账本落盘失败，可能重复上报：$error');
    }
  }

  static String _fingerprint(String type, String frames) {
    final head = frames.split('\n').take(5).join('\n');
    return sha256.convert(utf8.encode('$type\n$head')).toString();
  }

  /// 脱敏：去掉 URL、本地路径与长串疑似令牌。
  static String _scrub(String value) => value
      .replaceAll(RegExp(r'https?://\S+'), '<url>')
      .replaceAll(RegExp(r'(/[\w.\-]+)+/'), '<path>/')
      .replaceAll(RegExp(r'[A-Za-z]:\\[^\s]+'), '<path>')
      .replaceAll(RegExp(r'\b[A-Za-z0-9_\-]{32,}\b'), '<token>');
}
