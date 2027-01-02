import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as path;

import '../../android_exo_player.dart';
import '../../core_bridge.dart';
import '../../ios_av_player.dart';
import '../../ios_mpv_queue_player.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../playback_session.dart';

bool _mediaKitInitialized = false;

String? _bundledLinuxLibmpv() {
  final libDir = path.join(path.dirname(Platform.resolvedExecutable), 'lib');
  for (final name in const ['libmpv.so', 'libmpv.so.2', 'libmpv.so.1']) {
    final candidate = path.join(libDir, name);
    if (File(candidate).existsSync()) return candidate;
  }
  return null;
}

void ensureMediaKitInitialized() {
  if (_mediaKitInitialized) return;
  _mediaKitInitialized = true;
  MediaKit.ensureInitialized(
    libmpv: Platform.isLinux ? _bundledLinuxLibmpv() : null,
  );
}

Player _mpvPlayer(BufferMode bufferMode) {
  ensureMediaKitInitialized();
  final configuration = PlayerConfiguration(
    bufferSize: bufferMode.mpvDemuxerMaxBytes,
    logLevel: Platform.isIOS && !kReleaseMode
        ? MPVLogLevel.v
        : MPVLogLevel.error,
  );
  return Player(
    configuration: configuration,
    platformPlayer: Platform.isIOS
        ? IOSMpvQueuePlayer(configuration: configuration)
        : null,
  );
}

Player _avPlayerPlayer() {
  final configuration = const PlayerConfiguration();
  return Player(
    configuration: configuration,
    platformPlayer: IOSAvPlayer(configuration: configuration),
  );
}

Player _exoPlayer({
  required bool software,
  required bool lowMemory,
  required BufferMode bufferMode,
}) {
  final configuration = const PlayerConfiguration();
  return Player(
    configuration: configuration,
    platformPlayer: AndroidExoPlayer(
      configuration: configuration,
      software: software,
      lowMemory: lowMemory,
      bufferMode: bufferMode,
    ),
  );
}

class PlaybackHandle {
  PlaybackHandle({
    required AppRepository repository,
    required LocalStore store,
    required DramaDetail detail,
    required int index,
    double position = 0,
    bool autoplay = true,
    bool preopen = true,
    bool television = false,
  }) {
    final preferences = store.playbackPreferences;
    _bufferMode = preferences.bufferMode;
    final decoder = preferences.televisionDecoder;
    final useExoPlayer =
        Platform.isAndroid &&
        preferences.androidEngine == AndroidPlayerEngine.exoplayer;
    final Player main;
    final Player? standby;
    Player? fallback;
    if (useExoPlayer) {
      main = _exoPlayer(
        software: decoder == TelevisionDecoder.software,
        lowMemory: television,
        bufferMode: preferences.bufferMode,
      );
      standby = null;
      fallback = () => _mpv(decoder);
    } else if (Platform.isIOS &&
        preferences.playerEngine == PlayerEngine.avplayer) {
      // AVPlayer 低功耗直通；失败由会话层回退 mpv。MDK(fvp) 封装未就绪，
      // 选择 mdk 时暂回落 mpv，待 fvp 内核接入后补第三兜底。
      main = _avPlayerPlayer();
      standby = null;
      fallback = () => _mpv(decoder);
    } else {
      main = _mpv(decoder);
      standby = preopen && !Platform.isIOS ? _mpv(decoder) : null;
      fallback = null;
    }
    session = PlaybackSession(
      repository: repository,
      store: store,
      detail: detail,
      player: main,
      standby: standby,
      nativeFallback: fallback,
      index: index,
      position: position,
      autoplay: autoplay,
    );
  }

  PlaybackHandle.forSession(this.session);

  late final PlaybackSession session;
  BufferMode _bufferMode = BufferMode.balanced;
  final _videos = <Player, VideoController>{};

  VideoController? video(Player player) => _videos[player];

  Player _mpv(TelevisionDecoder decoder) {
    final player = _mpvPlayer(_bufferMode);
    final configuration =
        Platform.isAndroid && decoder == TelevisionDecoder.hardwareDirect
        ? const VideoControllerConfiguration(
            vo: 'mediacodec_embed',
            hwdec: 'mediacodec',
          )
        : VideoControllerConfiguration(
            enableHardwareAcceleration:
                !Platform.isIOS ||
                decoder == TelevisionDecoder.optimized ||
                decoder == TelevisionDecoder.hardwareDirect,
          );
    _videos[player] = VideoController(player, configuration: configuration);
    return player;
  }

  void dispose() => session.dispose();
}
