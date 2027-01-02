import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'app_language.dart';
import 'android_exo_player.dart';
import 'models.dart';

/// iOS 系统 AVPlayer 备选内核。
///
/// 范式参照 [AndroidExoPlayer]：Dart 侧实现 [PlatformPlayer]，通过 MethodChannel
/// `duanju/avplayer` 与原生 Swift 层通信，视频面走原生裸 playerLayer 平台视图
/// （surfaceViewId），对齐红果单播放器单图层，不抽帧到 Flutter 纹理。mpv 仍是
/// 默认内核；选中本内核后，原生侧未接通时通道调用
/// 抛错并由会话层报错，不会静默黑屏。
///
/// 能力边界（与 mpv 链路相比）：
/// - 普通 http/https/m3u8 流 + 请求头：走 AVPlayer 原生播放；
/// - sample 级 CENC：复用壳原生 Go 本地代理，拿到的是明文 http 流；
/// - mpv 整文件 decryption_key 喂法：AVPlayer 不支持，这类流需在原生侧单独适配；
/// - 连播：AVQueuePlayer 排队连播，无缝预缓冲平滑度不及 mpv；
/// - 弹幕/内嵌字幕：降级处理。
class IOSAvPlayer extends PlatformPlayer implements SeamlessQueuePlayer {
  IOSAvPlayer({required super.configuration}) {
    _ensureHandler();
    unawaited(_initialize());
  }

  static const _channel = MethodChannel('duanju/avplayer');
  static final _instances = <int, IOSAvPlayer>{};
  static var _handlerBound = false;

  static void _ensureHandler() {
    if (_handlerBound) return;
    _handlerBound = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'event') return;
      final arguments = call.arguments;
      if (arguments is! Map) return;
      final id = arguments['id'];
      if (id is! int) return;
      _instances[id]?._onEvent(arguments);
    });
  }

  final ValueNotifier<int?> textureId = ValueNotifier<int?>(null);
  final ValueNotifier<int?> surfaceViewId = ValueNotifier<int?>(null);
  final ValueNotifier<bool> externalActive = ValueNotifier<bool>(false);
  final ValueNotifier<bool> pipActive = ValueNotifier<bool>(false);
  final ValueNotifier<bool> pipSupported = ValueNotifier<bool>(false);
  final ValueNotifier<bool> pipPossible = ValueNotifier<bool>(false);
  final ValueNotifier<Rect> videoCrop = ValueNotifier<Rect>(
    const Rect.fromLTRB(0, 0, 1, 1),
  );
  final _transitionController =
      StreamController<({String tag, bool auto})>.broadcast();

  int? _id;
  bool _useSurfaceView = false;
  bool _disposed = false;
  bool _ready = false;
  Object? _initError;

  bool get useSurfaceView => _useSurfaceView;

  @override
  Stream<({String tag, bool auto})> get onQueueTransition =>
      _transitionController.stream;

  Future<void> _initialize() async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('create', {});
      if (_disposed) {
        final createdId = result?['id'];
        if (createdId is int) {
          unawaited(
            _channel
                .invokeMethod<void>('dispose', {'id': createdId})
                .catchError((Object _) {}),
          );
        }
        return;
      }
      final id = result?['id'] as int?;
      final useSurfaceView = result?['useSurfaceView'] == true;
      final texture = (result?['textureId'] as num?)?.toInt();
      if (id == null || (!useSurfaceView && texture == null)) {
        throw StateError(tr('无法初始化系统播放器'));
      }
      _id = id;
      _useSurfaceView = useSurfaceView;
      _instances[id] = this;
      if (useSurfaceView) {
        textureId.value = null;
        surfaceViewId.value = id;
      } else {
        surfaceViewId.value = null;
        textureId.value = texture;
      }
      _ready = true;
      if (!completer.isCompleted) completer.complete();
      configuration.ready?.call();
      unawaited(_refreshPipSupported());
    } catch (error, stack) {
      _initError = error;
      if (!completer.isCompleted) completer.completeError(error, stack);
      if (!_disposed) {
        errorController.add(tr('系统播放器初始化失败: {0}', [error]));
      }
    }
  }

  Future<int?> _requireId() async {
    if (_disposed) return null;
    if (!_ready) {
      try {
        await completer.future;
      } catch (_) {
        return null;
      }
    }
    return _disposed ? null : _id;
  }

  void _onEvent(Map<Object?, Object?> event) {
    if (_disposed) return;
    switch (event['type']) {
      case 'state':
        final playing = event['playing'] == true;
        final completed = event['completed'] == true;
        final buffering = event['buffering'] == true;
        final position = Duration(
          milliseconds: (event['positionMs'] as num? ?? 0).toInt(),
        );
        final buffer = Duration(
          milliseconds: (event['bufferedMs'] as num? ?? 0).toInt(),
        );
        final duration = Duration(
          milliseconds: (event['durationMs'] as num? ?? 0).toInt(),
        );
        state = state.copyWith(
          playing: playing,
          completed: completed,
          buffering: buffering,
          position: position,
          buffer: buffer,
          duration: duration,
        );
        playingController.add(playing);
        completedController.add(completed);
        bufferingController.add(buffering);
        positionController.add(position);
        bufferController.add(buffer);
        durationController.add(duration);
      case 'progress':
        final position = Duration(
          milliseconds: (event['positionMs'] as num? ?? 0).toInt(),
        );
        final buffer = Duration(
          milliseconds: (event['bufferedMs'] as num? ?? 0).toInt(),
        );
        final duration = Duration(
          milliseconds: (event['durationMs'] as num? ?? 0).toInt(),
        );
        final durationChanged = duration != state.duration;
        final bufferChanged = buffer != state.buffer;
        final positionChanged = position != state.position;
        if (!durationChanged && !bufferChanged && !positionChanged) return;
        state = state.copyWith(
          position: position,
          buffer: buffer,
          duration: duration,
        );
        if (durationChanged) durationController.add(duration);
        if (bufferChanged) bufferController.add(buffer);
        if (positionChanged) positionController.add(position);
      case 'playbackState':
        final buffering = event['buffering'] == true;
        final completed = event['completed'] == true;
        final playing = event['playing'] == true;
        final bufferingChanged = buffering != state.buffering;
        final completedChanged = completed != state.completed;
        final playingChanged = playing != state.playing;
        if (!bufferingChanged && !completedChanged && !playingChanged) return;
        state = state.copyWith(
          buffering: buffering,
          completed: completed,
          playing: playing,
        );
        if (bufferingChanged) bufferingController.add(buffering);
        if (playingChanged) playingController.add(playing);
        if (completedChanged) completedController.add(completed);
      case 'videoSize':
        final width = (event['width'] as num? ?? 0).toInt();
        final height = (event['height'] as num? ?? 0).toInt();
        final rotation = (event['rotation'] as num? ?? 0).toInt();
        if (width <= 0 || height <= 0) return;
        final params = VideoParams(
          w: width,
          h: height,
          dw: width,
          dh: height,
          rotate: rotation,
        );
        state = state.copyWith(
          width: width,
          height: height,
          videoParams: params,
        );
        widthController.add(width);
        heightController.add(height);
        videoParamsController.add(params);
        unawaited(_refreshPipSupported());
      case 'tracks':
        final hasVideo = event['hasVideo'] == true;
        final hasAudio = event['hasAudio'] == true;
        final tracks = Tracks(
          video: [
            VideoTrack.auto(),
            VideoTrack.no(),
            if (hasVideo) const VideoTrack('0', null, null),
          ],
          audio: [
            AudioTrack.auto(),
            AudioTrack.no(),
            if (hasAudio) const AudioTrack('0', null, null),
          ],
          subtitle: [SubtitleTrack.auto(), SubtitleTrack.no()],
        );
        state = state.copyWith(tracks: tracks);
        tracksController.add(tracks);
      case 'rate':
        final rate = (event['rate'] as num? ?? 1.0).toDouble();
        if (rate == state.rate) return;
        state = state.copyWith(rate: rate);
        rateController.add(rate);
      case 'volume':
        final volume = (event['volume'] as num? ?? 100.0).toDouble();
        if (volume == state.volume) return;
        state = state.copyWith(volume: volume);
        volumeController.add(volume);
      case 'transition':
        final tag = event['tag'] as String? ?? '';
        final auto = event['auto'] == true;
        if (tag.isNotEmpty) {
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
          _transitionController.add((tag: tag, auto: auto));
        }
      case 'subtitle':
        final lines = [
          for (final line in event['lines'] as List? ?? const [])
            if (line is String && line.isNotEmpty) line,
        ];
        state = state.copyWith(subtitle: lines);
        subtitleController.add(lines);
      case 'externalPlayback':
        externalActive.value = event['active'] == true;
      case 'pip':
        pipActive.value = event['active'] == true;
        if (event['possible'] is bool) {
          pipPossible.value = event['possible'] == true;
        }
      case 'error':
        final message = event['message'] as String? ?? tr('播放出错');
        errorController.add(message);
    }
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    final id = await _requireId();
    if (id == null) {
      if (_disposed) return;
      throw _initError ?? StateError(tr('无法初始化系统播放器'));
    }
    final Media media;
    if (playable is Media) {
      media = playable;
    } else if (playable is Playlist && playable.medias.isNotEmpty) {
      media =
          playable.medias[playable.index.clamp(0, playable.medias.length - 1)];
    } else {
      return;
    }
    final tag = media.extras?['tag']?.toString();
    await _channel.invokeMethod<void>('open', {
      'id': id,
      'url': media.uri,
      'headers': media.httpHeaders ?? const <String, String>{},
      'startMs': media.start?.inMilliseconds ?? 0,
      'play': play,
      'tag': tag,
      'cacheKey': media.extras?['cacheKey']?.toString(),
    });
    unawaited(_refreshPipSupported());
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
    final id = await _requireId();
    if (id == null) return;
    await _channel.invokeMethod<void>('setNext', {
      'id': id,
      'url': url,
      'headers': headers,
      'tag': tag,
      'cacheKey': cacheKey,
      'subtitles': [for (final subtitle in subtitles) subtitle.toJson()],
    });
  }

  @override
  Future<void> clearNextItem() async {
    final id = await _requireId();
    if (id == null) return;
    await _channel.invokeMethod<void>('clearNext', {'id': id});
  }

  @override
  Future<bool> advanceNextItem({bool play = true}) async {
    final id = await _requireId();
    if (id == null) return false;
    return await _channel.invokeMethod<bool>('advanceNext', {
          'id': id,
          'play': play,
        }) ??
        false;
  }

  @override
  Future<int?> networkSpeedBytesPerSecond() async {
    final id = await _requireId();
    if (id == null) return null;
    final value = await _channel.invokeMethod<num>('networkSpeed', {'id': id});
    return value?.toInt();
  }

  @override
  Future<Map<String, Object?>?> videoDiagnostics() async {
    final id = await _requireId();
    if (id == null) return null;
    return _channel.invokeMapMethod<String, Object?>('diagnostics', {'id': id});
  }

  /// 手动进入系统画中画；仅用户点击触发，不做退后台自动进。
  Future<bool> pipStart() async {
    final id = await _requireId();
    if (id == null) return false;
    return await _channel.invokeMethod<bool>('pipStart', {'id': id}) ?? false;
  }

  Future<void> pipStop() async {
    final id = await _requireId();
    if (id == null) return;
    await _channel.invokeMethod<void>('pipStop', {'id': id});
  }

  Future<Map<String, Object?>?> pipStatus() async {
    final id = await _requireId();
    if (id == null) return null;
    return _channel.invokeMapMethod<String, Object?>('pipStatus', {'id': id});
  }

  Future<void> _refreshPipSupported() async {
    final status = await pipStatus();
    pipSupported.value = status?['supported'] == true;
    pipPossible.value = status?['possible'] == true;
  }

  @override
  Future<void> play() async {
    final id = await _requireId();
    if (id == null) return;
    await _channel.invokeMethod<void>('play', {'id': id});
  }

  @override
  Future<void> pause() async {
    final id = await _requireId();
    if (id == null) return;
    await _channel.invokeMethod<void>('pause', {'id': id});
  }

  @override
  Future<void> playOrPause() => state.playing ? pause() : play();

  @override
  Future<void> stop() async {
    final id = await _requireId();
    if (id == null) return;
    await _channel.invokeMethod<void>('stop', {'id': id});
  }

  @override
  Future<void> seek(Duration duration) async {
    final id = await _requireId();
    if (id == null) return;
    final target = duration < Duration.zero ? Duration.zero : duration;
    state = state.copyWith(position: target);
    positionController.add(target);
    await _channel.invokeMethod<void>('seek', {
      'id': id,
      'positionMs': target.inMilliseconds,
    });
  }

  @override
  Future<void> setRate(double rate) async {
    final id = await _requireId();
    if (id == null) return;
    await _channel.invokeMethod<void>('setRate', {'id': id, 'rate': rate});
  }

  @override
  Future<void> setVolume(double volume) async {
    final id = await _requireId();
    if (id == null) return;
    await _channel.invokeMethod<void>('setVolume', {
      'id': id,
      'volume': volume,
    });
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
  Future<int> get handle async => (await _requireId()) ?? 0;

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final id = _id;
    _id = null;
    if (id != null) {
      _instances.remove(id);
      try {
        await _channel.invokeMethod<void>('dispose', {'id': id});
      } catch (_) {}
    }
    _useSurfaceView = false;
    surfaceViewId.value = null;
    textureId.value = null;
    videoCrop.value = const Rect.fromLTRB(0, 0, 1, 1);
    externalActive.value = false;
    pipActive.value = false;
    pipSupported.value = false;
    pipPossible.value = false;
    await _transitionController.close();
    await super.dispose();
  }
}
