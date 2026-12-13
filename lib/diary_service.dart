import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;

class DiaryService {
  static final List<String> _entries = <String>[];
  static const int maxEntries = 500;
  static String? nativeLogPath;
  static String _nativeText = '';
  static int _clears = 0;
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  // 播放调试日记要能跨启动看到，所以除了内存里的一份，还落一个
  // logs/diary.log（和原生诊断日志同目录），打开页面时回读。
  static final List<String> _pending = <String>[];
  static Timer? _flushTimer;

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

  static List<String> get entries => List<String>.unmodifiable([
    ..._entries,
    if (_nativeText.isNotEmpty) ..._nativeText.split('\n'),
  ]);

  static Future<void> clear() async {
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
    if (_entries.isNotEmpty) return;
    final target = diaryLogPath;
    if (target == null) return;
    RandomAccessFile? handle;
    try {
      final file = File(target);
      if (!await file.exists()) return;
      final length = await file.length();
      if (length == 0) return;
      final start = length > 128 * 1024 ? length - 128 * 1024 : 0;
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
        final start = size > 128 * 1024 ? size - 128 * 1024 : 0;
        await file.setPosition(start);
        final text = utf8.decode(
          await file.read(size - start),
          allowMalformed: true,
        );
        for (final line in text.split('\n').skip(start > 0 ? 1 : 0)) {
          try {
            final event = jsonDecode(line) as Map<String, dynamic>;
            final name = event['event'] as String? ?? '';
            if (name.startsWith('stream.')) {
              lines.add(_nativeLine(event, name.substring('stream.'.length)));
            } else if (name == 'video.decoder') {
              final time = DateTime.parse(event['time'] as String).toLocal();
              lines.add('[${_clock(time)}] [Video] ${event['message']}');
            }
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
        .skip(lines.length > 500 ? lines.length - 500 : 0)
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


