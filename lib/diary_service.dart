import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;

class DiaryService {
  static final List<String> _entries = <String>[];
  static const int maxEntries = 2000;
  static String? nativeLogPath;
  static String _nativeText = '';
  static int _clears = 0;
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  // 播放调试日记要能跨启动看到，所以除了内存里的一份，还落一个
  // logs/diary.log（和原生诊断日志同目录），打开页面时回读。
  static final List<String> _pending = <String>[];
  static Timer? _flushTimer;

  /// 上一轮落盘的日记只读一次。以前用「_entries 非空」判断，
  /// 结果启动日志先写进来，历史永远读不回，重启后只剩生命周期。
  static bool _restored = false;

  static String? get diaryLogPath {
    final native = nativeLogPath;
    if (native == null) return null;
    return path.join(path.dirname(native), 'diary.log');
  }

  static void _scheduleFlush() {
    _flushTimer ??= Timer(const Duration(seconds: 1), () {
      _flushTimer = null;
      unawaited(_flush());
    });
  }

  static Future<void> _flush() async {
    final target = diaryLogPath;
    if (target == null || _pending.isEmpty) return;
    final text = _pending.join('\n');
    _pending.clear();
    try {
      await File(target).writeAsString('$text\n', mode: FileMode.append);
    } on FileSystemException {
      return;
    }
  }

  static void add(String message) {
    final entry = '[${_clock(DateTime.now())}] $message';
    _entries.add(entry);
    if (_entries.length > maxEntries) {
      _entries.removeRange(0, _entries.length - maxEntries);
    }
    revision.value++;
    _pending.add(entry);
    if (_pending.length >= 20) {
      unawaited(_flush());
    } else {
      _scheduleFlush();
    }
    debugPrint('[Diary] $message');
  }

  static final Map<String, DateTime> _throttledAt = {};

  /// 同一 key 一分钟内只记一条。落盘失败这类可能被串行队列反复触发
  /// 的静默异常用它落日志：既不再无声无息，也不会把 500 条日记刷满。
  static void addThrottled(String key, String message) {
    final now = DateTime.now();
    final last = _throttledAt[key];
    if (last != null && now.difference(last) < const Duration(minutes: 1)) {
      return;
    }
    _throttledAt[key] = now;
    add(message);
  }

  /// Dart 记录与原生事件按时间合成一条流（原来是两段直接拼，
  /// 前后顺序是乱的），时间戳只到时分秒，跨午夜按「更晚即前天」修正。
  static List<String> get entries {
    final merged = <({DateTime at, int order, String line})>[];
    var order = 0;
    void push(String line) {
      if (line.trim().isEmpty) return;
      merged.add((at: _stamp(line) ?? DateTime.now(), order: order++, line: line));
    }

    for (final line in _entries) {
      push(line);
    }
    if (_nativeText.isNotEmpty) {
      for (final line in _nativeText.split('\n')) {
        push(line);
      }
    }
    merged.sort((a, b) {
      final byTime = a.at.compareTo(b.at);
      return byTime != 0 ? byTime : a.order.compareTo(b.order);
    });
    return List<String>.unmodifiable(merged.map((item) => item.line));
  }

  static final RegExp _stampPattern = RegExp(r'^\[(\d{1,2}):(\d{2}):(\d{2})\.(\d)\d*\]');

  static DateTime? _stamp(String line) {
    final match = _stampPattern.firstMatch(line);
    if (match == null) return null;
    final now = DateTime.now();
    final at = DateTime(
      now.year,
      now.month,
      now.day,
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
      int.parse(match.group(4)!) * 100,
    );
    // 日记里没有日期，只认时分秒：比现在晚的就是昨天写的。
    return at.isAfter(now.add(const Duration(minutes: 1)))
        ? at.subtract(const Duration(days: 1))
        : at;
  }

  static Future<void> clear() async {
    _restored = true;
    _entries.clear();
    _pending.clear();
    _throttledAt.clear();
    _nativeText = '';
    _clears++;
    revision.value++;
    final target = diaryLogPath;
    if (target != null) {
      try {
        await File(target).delete();
      } on FileSystemException {
        // 没写过就没有文件，忽略。
      }
    }
    final logPath = nativeLogPath;
    if (logPath == null) return;
    for (final name in [logPath, '$logPath.1', '$logPath.2']) {
      try {
        await File(name).delete();
      } on FileSystemException {
        continue;
      }
    }
  }

  static String get fullText => [_entries.join('\n'), _nativeText].join('\n');

  /// 启动后第一次打开日记页时，把上一轮落盘的日记读回内存。
  static Future<void> _restoreDiary() async {
    if (_restored) return;
    _restored = true;
    final target = diaryLogPath;
    if (target == null) return;
    RandomAccessFile? handle;
    try {
      final file = File(target);
      if (!await file.exists()) return;
      final length = await file.length();
      if (length == 0) return;
      final start = length > 1024 * 1024 ? length - 1024 * 1024 : 0;
      handle = await file.open();
      await handle.setPosition(start);
      final text = utf8.decode(
        await handle.read(length - start),
        allowMalformed: true,
      );
      final lines = text
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .toList();
      if (start > 0 && lines.isNotEmpty) lines.removeAt(0);
      final kept = lines.length > maxEntries
          ? lines.sublist(lines.length - maxEntries)
          : lines;
      _entries
        ..clear()
        ..addAll(kept);
    } on FileSystemException {
      return;
    } finally {
      await handle?.close();
    }
  }

  static Future<void> refreshNativeLogs() async {
    final logPath = nativeLogPath;
    if (logPath == null) return;
    final clears = _clears;
    await _restoreDiary();
    final lines = <String>[];
    for (final name in ['$logPath.1', logPath]) {
      RandomAccessFile? file;
      try {
        file = await File(name).open();
        final size = await file.length();
        final start = size > 1024 * 1024 ? size - 1024 * 1024 : 0;
        await file.setPosition(start);
        final text = utf8.decode(
          await file.read(size - start),
          allowMalformed: true,
        );
        for (final line in text.split('\n').skip(start > 0 ? 1 : 0)) {
          try {
            final event = jsonDecode(line) as Map<String, dynamic>;
            final eventName = event['event'] as String? ?? '';
            if (eventName.isEmpty) continue;
            if (eventName.startsWith('stream.')) {
              lines.add(_nativeLine(event, eventName.substring('stream.'.length)));
              continue;
            }
            // 除播放流之外的事件也全部带上：以前只挑两类，
            // 播放器/下载/代理的报错全被丢掉了。
            final time = DateTime.tryParse(event['time'] as String? ?? '');
            final parts = <String>[
              '[${time == null ? "--:--:--.0" : _clock(time.toLocal())}]',
              '[$eventName]',
              if ((event['level'] as String? ?? '').isNotEmpty)
                '${event['level']}',
              if ((event['source'] as String? ?? '').isNotEmpty)
                '@${event['source']}',
              if ((event['host'] as String? ?? '').isNotEmpty)
                '${event['host']}',
              if (event['httpStatus'] != null) 'HTTP ${event['httpStatus']}',
              '${event['message'] ?? ''}',
            ].where((part) => part.isNotEmpty).toList();
            lines.add(parts.join(' '));
          } catch (_) {}
        }
      } on FileSystemException {
        continue;
      } finally {
        await file?.close();
      }
    }
    if (clears != _clears) return;
    _nativeText = lines
        .skip(lines.length > 4000 ? lines.length - 4000 : 0)
        .join('\n');
  }

  static String _nativeLine(Map<String, dynamic> event, String name) {
    final time = DateTime.parse(event['time'] as String).toLocal();
    final status = event['httpStatus'];
    return [
      '[${_clock(time)}] [Stream] $name',
      event['host'],
      if (status != null) 'HTTP $status',
      event['responseType'],
      event['message'],
    ].whereType<String>().where((part) => part.isNotEmpty).join(' ');
  }

  static String _clock(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}:${time.second.toString().padLeft(2, '0')}.${time.millisecond ~/ 100}';
}


