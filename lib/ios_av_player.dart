import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:video_player/video_player.dart' as vp;

import 'app_language.dart';
import 'models.dart';

/// iOS 备选内核（官方 `video_player` 标准链路）。
///
/// 对外契约与旧自研桥版本完全一致：类名 [IOSAvPlayer]、`state`/各 `Stream`、
/// 播放控制方法、`textureId`/`surfaceViewId`/`externalActive`/`pipActive`/
/// `pipSupported`/`videoCrop` 等 ValueNotifier 都保留，上层 `is IOSAvPlayer`
/// 判断、nativeFallback 回退 mpv 无需改动。
///
/// 内部不再走自研 MethodChannel 桥，改为官方 `VideoPlayerController` + 官方
/// `VideoPlayer` 视图，AirPlay 外部视频播放走 Apple 标准 AVFoundation 接法。
///
/// 能力边界：
/// - 普通 http/https/m3u8 流 + 请求头：走官方链路；
/// - 加密片：复用壳原生 Go 本地代理拿到的明文/回环地址；
/// - 连播：官方一次一个源，切源时重建 controller，无预加载无缝队列；
/// - 画中画：官方 2.12 未暴露手动进入/退出接口，PiP 相关能力暂以占位保留，
///   待原生插件补齐后再接；
/// - 弹幕/内嵌字幕：降级处理。
class IOSAvPlayer extends PlatformPlayer implements SeamlessQueuePlayer {
  IOSAvPlayer({required super.configuration}) {
    // 官方 controller 按需在 open 时创建；这里直接就绪，避免会话层等待原生实例。
    if (!completer.isCompleted) completer.complete();
    configuration.ready?.call();
  }

  final ValueNotifier<int?> textureId = ValueNotifier<int?>(null);
  final ValueNotifier<int?> surfaceViewId = ValueNotifier<int?>(null);
  final ValueNotifier<bool> externalActive = ValueNotifier<bool>(false);
  final ValueNotifier<bool> pipActive = ValueNotifier<bool>(false);
  final ValueNotifier<bool> pipSupported = ValueNotifier<bool>(false);
  final ValueNotifier<Rect> videoCrop = ValueNotifier<Rect>(
    const Rect.fromLTRB(0, 0, 1, 1),
  );

  /// 官方 controller 创建/释放时通知视图层重建。
  final ValueNotifier<vp.VideoPlayerController?> controllerReady =
      ValueNotifier<vp.VideoPlayerController?>(null);
  final _transitionController =
      StreamController<({String tag, bool auto})>.broadcast();

  vp.VideoPlayerController? _controller;
  Timer? _positionTimer;
  bool _disposed = false;
  bool _tracksPushed = false;
  String? _currentTag;
  _NextItem? _next;

  /// 供官方 `VideoPlayer` 控件取底层 controller。
  vp.VideoPlayerController? get officialController => _controller;

  bool get useSurfaceView => true;

  @override
  Stream<({String tag, bool auto})> get onQueueTransition =>
      _transitionController.stream;

  Future<Media?> _resolveMedia(Playable playable) async {
    if (playable is Media) return playable;
    if (playable is Playlist && playable.medias.isNotEmpty) {
      final index = playable.index.clamp(0, playable.medias.length - 1);
      return playable.medias[index];
    }
    return null;
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    if (_disposed) return;
    _tracksPushed = false;
    final media = await _resolveMedia(playable);
    if (media == null) return;

    final uri = media.uri;
    if (uri.isEmpty) {
      throw StateError(tr('站源未返回播放地址，请重试'));
    }
    final headers = media.httpHeaders ?? const <String, String>{};
    final startMs = media.start?.inMilliseconds ?? 0;
    final tag = media.extras?['tag']?.toString();

    await _releaseController();
    if (_disposed) return;

    final controller = vp.VideoPlayerController.networkUrl(
      Uri.parse(uri),
      httpHeaders: headers,
      viewType: vp.VideoViewType.platformView,
    );
    _controller = controller;
    controller.addListener(_sync);

    try {
      await controller.initialize();
    } catch (error) {
      controller.removeListener(_sync);
      await controller.dispose().catchError((Object _) {});
      _controller = null;
      controllerReady.value = null;
      if (!_disposed) {
        errorController.add(tr('系统播放器初始化失败: {0}', [error]));
      }
      return;
    }

    // 初始化后可能已被 dispose / 切到新源。
    if (_disposed || controller != _controller) {
      await controller.dispose().catchError((Object _) {});
      return;
    }

    _currentTag = tag;
    controllerReady.value = controller;
    if (tag != null && tag.isNotEmpty) {
      _transitionController.add((tag: tag, auto: false));
    }
    state = state.copyWith(
      completed: false,
      position: Duration.zero,
      duration: Duration.zero,
      buffer: Duration.zero,
    );
    completedController.add(false);
    durationController.add(Duration.zero);
    bufferController.add(Duration.zero);
    positionController.add(Duration.zero);

    if (startMs > 0) {
      await controller.seekTo(Duration(milliseconds: startMs));
    }
    _startTimer();
    _sync();

    if (play) {
      await controller.play();
    } else {
      await controller.pause();
    }
  }

  @override
  Future<void> setNextItem(
    String url, {
    Map<String, String> headers = const {},
    required String tag,
    String? cacheKey,
    bool preCache = true,
    List<ExternalSubtitle> subtitles = const [],
  }) async {
    _next = _NextItem(url: url, headers: headers, tag: tag);
  }

  @override
  Future<void> clearNextItem() async {
    _next = null;
  }

  @override
  Future<bool> advanceNextItem({bool play = true}) async {
    final next = _next;
    if (next == null) return false;
    _next = null;
    final media = Media(
      next.url,
      extras: {'tag': next.tag},
      httpHeaders: next.headers,
    );
    await open(media, play: play);
    return true;
  }

  @override
  Future<int?> networkSpeedBytesPerSecond() async => null;

  @override
  Future<Map<String, Object?>?> videoDiagnostics() async {
    final controller = _controller;
    if (controller == null) return null;
    final value = controller.value;
    return <String, Object?>{
      'engine': 'avplayer',
      'initialized': value.isInitialized,
      'playing': value.isPlaying,
      'buffering': value.isBuffering,
      'completed': value.isCompleted,
      'positionMs': value.position.inMilliseconds,
      'durationMs': value.duration.inMilliseconds,
      'width': value.size.width.round(),
      'height': value.size.height.round(),
      'rate': value.playbackSpeed,
      'volume': value.volume,
      'externalActive': externalActive.value,
      'error': value.errorDescription,
    };
  }

  /// 手动进入系统画中画；官方链路暂未接原生 PiP，占位返回不可用。
  Future<bool> pipStart() async => false;

  Future<void> pipStop() async {}

  Future<Map<String, Object?>?> pipStatus() async {
    return <String, Object?>{
      'supported': pipSupported.value,
      'active': pipActive.value,
    };
  }

  @override
  Future<void> play() async {
    await _controller?.play();
  }

  @override
  Future<void> pause() async {
    await _controller?.pause();
  }

  @override
  Future<void> playOrPause() => state.playing ? pause() : play();

  @override
  Future<void> stop() async {
    await _controller?.pause();
  }

  @override
  Future<void> seek(Duration duration) async {
    final target = duration < Duration.zero ? Duration.zero : duration;
    state = state.copyWith(position: target);
    positionController.add(target);
    await _controller?.seekTo(target);
  }

  @override
  Future<void> setRate(double rate) async {
    if (rate <= 0) return;
    await _controller?.setPlaybackSpeed(rate);
  }

  @override
  Future<void> setVolume(double volume) async {
    // 状态口径保持 0..100；官方控制器音量为 0..1。
    await _controller?.setVolume((volume / 100).clamp(0.0, 1.0));
  }

  @override
  Future<void> setPitch(double pitch) async {}

  @override
  Future<void> setPlaylistMode(PlaylistMode playlistMode) async {}

  @override
  Future<void> setShuffle(bool shuffle) async {}

  @override
  Future<void> setAudioDevice(AudioDevice audioDevice) async {}

  @override
  Future<void> setVideoTrack(VideoTrack track) async {}

  @override
  Future<void> setAudioTrack(AudioTrack track) async {}

  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) async {}

  @override
  Future<int> get handle async => 0;

  void _startTimer() {
    _positionTimer?.cancel();
    _positionTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      _sync();
    });
  }

  void _stopTimer() {
    _positionTimer?.cancel();
    _positionTimer = null;
  }

  void _sync() {
    final controller = _controller;
    if (controller == null || _disposed) return;
    final value = controller.value;

    if (value.isPlaying != state.playing) {
      state = state.copyWith(playing: value.isPlaying);
      playingController.add(value.isPlaying);
    }
    if (value.isCompleted != state.completed) {
      state = state.copyWith(completed: value.isCompleted);
      completedController.add(value.isCompleted);
    }
    if (value.isBuffering != state.buffering) {
      state = state.copyWith(buffering: value.isBuffering);
      bufferingController.add(value.isBuffering);
    }

    if (value.duration != state.duration) {
      state = state.copyWith(duration: value.duration);
      durationController.add(value.duration);
    }
    if (value.position != state.position) {
      state = state.copyWith(position: value.position);
      positionController.add(value.position);
    }

    if (value.buffered.isNotEmpty) {
      final bufferedEnd = value.buffered.last.end;
      if (bufferedEnd != state.buffer) {
        state = state.copyWith(buffer: bufferedEnd);
        bufferController.add(bufferedEnd);
      }
    }

    if (value.size.width > 0 && value.size.height > 0) {
      final width = value.size.width.round();
      final height = value.size.height.round();
      if (width != state.width || height != state.height) {
        final params = VideoParams(
          w: width,
          h: height,
          dw: width,
          dh: height,
          rotate: value.rotationCorrection,
        );
        state = state.copyWith(width: width, height: height, videoParams: params);
        widthController.add(width);
        heightController.add(height);
        videoParamsController.add(params);
      }
      if (!_tracksPushed) {
        _tracksPushed = true;
        final tracks = Tracks(
          video: [
            VideoTrack.auto(),
            VideoTrack.no(),
            const VideoTrack('0', null, null),
          ],
          audio: [
            AudioTrack.auto(),
            AudioTrack.no(),
            const AudioTrack('0', null, null),
          ],
          subtitle: [SubtitleTrack.auto(), SubtitleTrack.no()],
        );
        state = state.copyWith(tracks: tracks);
        tracksController.add(tracks);
      }
    }

    final volume = value.volume * 100;
    if ((volume - state.volume).abs() > 0.5) {
      state = state.copyWith(volume: volume);
      volumeController.add(volume);
    }
    if (value.playbackSpeed != state.rate) {
      state = state.copyWith(rate: value.playbackSpeed);
      rateController.add(value.playbackSpeed);
    }

    if (value.hasError) {
      errorController.add(value.errorDescription ?? tr('播放出错'));
    }
  }

  Future<void> _releaseController() async {
    final controller = _controller;
    _controller = null;
    controllerReady.value = null;
    if (controller == null) return;
    controller.removeListener(_sync);
    try {
      await controller.dispose();
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _stopTimer();
    await _releaseController();
    _next = null;
    _currentTag = null;
    _tracksPushed = false;
    textureId.value = null;
    surfaceViewId.value = null;
    videoCrop.value = const Rect.fromLTRB(0, 0, 1, 1);
    externalActive.value = false;
    pipActive.value = false;
    pipSupported.value = false;
    await _transitionController.close();
    await super.dispose();
  }
}

class _NextItem {
  const _NextItem({
    required this.url,
    required this.headers,
    required this.tag,
  });

  final String url;
  final Map<String, String> headers;
  final String tag;
}
