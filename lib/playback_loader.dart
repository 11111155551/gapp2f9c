import 'dart:async';

import 'app_language.dart';
import 'core_bridge.dart';
import 'models.dart';

class PlaybackLoader {
  PlaybackLoader(
    this.repository, {
    this.retryDelay = const Duration(seconds: 1),
  });

  final AppRepository repository;

  /// 解析失败自动重试的退避间隔（测试可注入零延迟）。
  final Duration retryDelay;
  int _generation = 0;
  bool _closed = false;

  /// 最多尝试次数（含首次）：解析超时单次已等 25 秒，只重试一次，
  /// 避免坏源时黑屏转圈翻倍；第二次常命中核心侧已热的连接/缓存。
  static const maxAttempts = 2;

  Future<PlaybackPlan?> load(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool localOnly = false,
    bool online = false,
    bool retry = true,
  }) => _load(
    () async {
      if (online) {
        return repository.resolveOnline(drama, episode, quality: quality);
      }
      if (localOnly) {
        final plan = await repository.localPlayback(drama, episode);
        if (plan == null || !plan.local) {
          throw AppFailure(tr('本地视频不可用，请重新下载或选择在线播放。'), code: 'local_media');
        }
        return plan;
      }
      return repository.resolve(drama, episode, quality: quality);
    },
    // 本地文件不可用重试无意义；在线解析失败才自动重试。
    retry: retry && !localOnly,
  );

  Future<PlaybackPlan?> fallback(PlaybackPlan current) =>
      _load(() => repository.fallback(current));

  Future<PlaybackPlan?> use(PlaybackPlan prepared) =>
      _load(() async => prepared);

  static bool _retryable(Object error) =>
      error is! AppFailure ||
      (error.code != 'local_media' && error.code != 'source_login');

  Future<PlaybackPlan?> _load(
    Future<PlaybackPlan> Function() resolve, {
    bool retry = false,
  }) async {
    if (_closed) {
      return null;
    }
    final generation = ++_generation;
    for (var attempt = 1; ; attempt++) {
      try {
        await repository.cancelPlayback();
        if (_closed || generation != _generation) {
          return null;
        }
        final plan = await resolve();
        if (_closed || generation != _generation) {
          await repository.release(plan.session);
          return null;
        }
        return plan;
      } catch (error) {
        if (_closed || generation != _generation) {
          return null;
        }
        if (!retry || attempt >= maxAttempts || !_retryable(error)) {
          rethrow;
        }
        await Future<void>.delayed(retryDelay * attempt);
        if (_closed || generation != _generation) {
          return null;
        }
      }
    }
  }

  Future<void> close() async {
    _closed = true;
    _generation++;
    await repository.cancelPlayback();
  }
}
