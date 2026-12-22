import 'models.dart';

enum PlaybackRecoveryAction { alternative, refresh, stop }

class PlaybackRecovery {
  static const maxAttempts = 3;
  int _attempts = 0;
  bool _refreshed = false;

  void reset() {
    _attempts = 0;
    _refreshed = false;
  }

  /// [allowAlternative] 为假（只换站/关闭）时不走同线路备用路由，
  /// 只刷新一次播放地址，之后交上层换站或报错。
  PlaybackRecoveryAction next(
    PlaybackPlan plan, {
    bool allowAlternative = true,
  }) {
    if (_attempts >= maxAttempts) {
      return PlaybackRecoveryAction.stop;
    }
    if (allowAlternative && plan.hasAlternative) {
      _attempts++;
      return PlaybackRecoveryAction.alternative;
    }
    if (!_refreshed) {
      _attempts++;
      _refreshed = true;
      return PlaybackRecoveryAction.refresh;
    }
    return PlaybackRecoveryAction.stop;
  }
}

class PlaybackHealth {
  static const stallTimeout = Duration(seconds: 20);
  // 起播阶段（首帧还没出来、位置停在 0）：坏源往往清单能拉到但分片一直不出，
  // 不等 20s，10s 没进度就降级换站/换线，避免干等两轮共 40s。
  static const startupTimeout = Duration(seconds: 10);
  Duration? _position;
  DateTime? _lastProgress;

  void reset() {
    _position = null;
    _lastProgress = null;
  }

  bool stalled({
    required Duration position,
    required bool playing,
    required bool foreground,
    required DateTime now,
    bool startup = false,
  }) {
    if (!playing || !foreground || position != _position) {
      _position = position;
      _lastProgress = now;
      return false;
    }
    _lastProgress ??= now;
    final timeout = startup ? startupTimeout : stallTimeout;
    return now.difference(_lastProgress!) >= timeout;
  }
}

/// 自动换线：当前线路播放失败且恢复耗尽时，挑下一条未试过的
/// 线路（按线路顺序轮转）；全部试过返回 null，停下来报错，
/// 避免死循环。手动换线/换集时调用方清空 tried。
String? nextUntriedLineId(
  List<PlayLine> lines,
  String currentLineId,
  Set<String> tried,
) {
  if (lines.length < 2) return null;
  final start = lines.indexWhere((line) => line.id == currentLineId);
  for (var step = 1; step <= lines.length; step++) {
    final line = lines[(start + step) % lines.length];
    if (line.id != currentLineId &&
        line.episodes.isNotEmpty &&
        !tried.contains(line.id)) {
      return line.id;
    }
  }
  return null;
}

/// 自动换站候选：聚搜同名剧备选中剔除已试过的站点，同站只留
/// 第一份（组内已按 quickSearch/集数排序），保持原顺序。
List<Drama> untriedSourceCandidates(
  List<Drama> variants,
  Set<String> triedSources,
) {
  final seen = <String>{};
  return [
    for (final drama in variants)
      if (!triedSources.contains(drama.source) && seen.add(drama.source)) drama,
  ];
}
