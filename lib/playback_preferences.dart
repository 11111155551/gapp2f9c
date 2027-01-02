import 'dart:math' as math;
import 'dart:ui' show Size;

import 'app_language.dart';
import 'catalog_sort.dart';
import 'desktop_player_bindings.dart';
import 'playback_skip.dart' show clampSkipSeconds;

const playbackSpeeds = [.5, .75, 1.0, 1.1, 1.25, 1.5, 2.0, 3.0];

/// 自定义倍速范围与步进（滑杆/遥控左右键共用）。
const customSpeedMin = .25;
const customSpeedMax = 4.0;
const customSpeedStep = .05;

double clampCustomSpeed(double value) => value.isNaN
    ? 1.0
    : ((value.clamp(customSpeedMin, customSpeedMax) * 100).round() / 100)
          .toDouble();

String speedLabel(double speed) =>
    '${speed == speed.roundToDouble() ? speed.toInt() : speed}x';

const boostSpeeds = [1.5, 2.0, 2.5, 3.0, 4.0];
const danmakuColors = [
  0xFFFFFFFF,
  0xFFFFE066,
  0xFF66E0FF,
  0xFFFF8FB8,
  0xFF8CF08C,
];

enum AndroidPlayerEngine { exoplayer, mpv }

/// iOS 播放内核：
/// mpv 为现有默认（libmpv/ffmpeg 全能解码）；
/// avplayer 为苹果系统 AVPlayer（低功耗、系统硬解直通、投屏/PiP）；
/// mdk 为 fvp/libmdk（Metal 零拷贝、VideoToolbox 硬解、杜比视界/HDR，第三兜底内核）。
enum PlayerEngine {
  mpv('mpv'),
  avplayer('avplayer'),
  mdk('mdk');

  const PlayerEngine(this._name);
  final String _name;
  String get name => _name;
}

/// 播放失败时怎么办（设置 › 播放偏好 › 播放失败时）：
/// auto 先换本剧其他线路、仍失败再换其他站点的同名剧同集续播；
/// line 只换线；source 只换站；off 不自动换，停下来报错。
enum PlaybackFailureMode {
  auto('自动'),
  line('自动换线'),
  source('自动换站'),
  off('关闭');

  const PlaybackFailureMode(this._label);

  final String _label;
  String get label => tr(_label);

  bool get triesLine => this == auto || this == line;
  bool get triesSource => this == auto || this == source;
}

enum TelevisionDecoder { optimized, hardware, software, hardwareDirect }

/// 点播缓冲策略。网络差、源头抖的站用大缓冲最稳；切台看直播、
/// 或想拖动后立刻响应就用低延迟。直播流不受这里影响，始终小缓冲。
enum BufferMode {
  large('大缓冲'),
  balanced('自动'),
  lowLatency('低延迟');

  const BufferMode(this._label);

  final String _label;
  String get label => tr(_label);

  /// 对应 media_kit PlayerConfiguration.bufferSize（字节），与
  /// PlaybackSession._configure 里各档 demuxer 上限保持同一量级。
  int get mpvDemuxerMaxBytes => switch (this) {
        BufferMode.large => 512 << 20,
        BufferMode.balanced => 256 << 20,
        BufferMode.lowLatency => 16 << 20,
      };

  /// mpv `cache-secs` / `demuxer-readahead-secs`（秒）。
  int get mpvCacheSecs => switch (this) {
        BufferMode.large => 30,
        BufferMode.balanced => 15,
        BufferMode.lowLatency => 5,
      };

  /// mpv `demuxer-max-back-bytes`（字节），回溯缓冲上限。
  int get mpvDemuxerMaxBackBytes => switch (this) {
        BufferMode.large => 128 << 20,
        BufferMode.balanced => 64 << 20,
        BufferMode.lowLatency => 16 << 20,
      };
}

enum DanmakuCoverage {
  quarter(.25, '顶部四分之一'),
  half(.5, '顶部一半'),
  full(1, '全部');

  const DanmakuCoverage(this.fraction, this._label);

  final double fraction;
  final String _label;
  String get label => tr(_label);
}

enum DanmakuMerge {
  off(0, '关闭'),
  ten(10, '10 秒'),
  twenty(20, '20 秒'),
  thirty(30, '30 秒');

  const DanmakuMerge(this.seconds, this._label);

  final int seconds;
  final String _label;
  String get label => tr(_label);
}

enum VideoFit {
  auto('自动'),
  stretch('拉伸'),
  crop('裁切'),
  fitWidth('等宽'),
  fitHeight('等高'),
  original('原始'),
  ratio4x3('4:3'),
  ratio16x9('16:9');

  const VideoFit(this._label);

  final String _label;
  String get label => tr(_label);

  Size size(Size box, Size video, double pixelRatio) {
    final aspect = video.width / video.height;
    double long(double ratio) => aspect < 1 ? 1 / ratio : ratio;
    Size fit(double aspect, double Function(double, double) pick) {
      final height = pick(box.height, box.width / aspect);
      return Size(height * aspect, height);
    }

    return switch (this) {
      auto => fit(aspect, math.min),
      stretch => box,
      crop => fit(aspect, math.max),
      fitWidth => Size(box.width, box.width / aspect),
      fitHeight => Size(box.height * aspect, box.height),
      original => video / pixelRatio,
      ratio4x3 => fit(long(4 / 3), math.min),
      ratio16x9 => fit(long(16 / 9), math.min),
    };
  }
}

const danmakuScaleMin = .6;
const danmakuScaleMax = 2.0;

const danmakuStrokeMin = 0.0;
const danmakuStrokeMax = 6.0;

const danmakuShadowMin = 0.0;
const danmakuShadowMax = 12.0;

const danmakuSpeedMin = .5;
const danmakuSpeedMax = 2.0;

const danmakuWordLength = 40;
const danmakuWordLimit = 60;

/// 音量增强开启后的上限（200 约 +6dB）；关闭时上限为 100。
const volumeBoostMax = 200.0;

double volumeCap({required bool boost}) => boost ? volumeBoostMax : 100.0;

double clampVolume(double value, {required bool boost}) =>
    value.isFinite ? value.clamp(0.0, volumeCap(boost: boost)) : 0.0;

class PlaybackPreferences {
  const PlaybackPreferences({
    this.speed = 1,
    this.boostSpeed = 2,
    this.quality = 0,
    this.autoAdvance = true,
    this.reserveRecommend = true,
    this.failureMode = PlaybackFailureMode.auto,
    this.danmaku = true,
    this.danmakuScale = 1,
    this.danmakuColor = 0xFFFFFFFF,
    this.danmakuOpacity = 1,
    this.danmakuBold = true,
    this.danmakuStroke = 0,
    this.danmakuShadow = 3,
    this.danmakuCoverage = DanmakuCoverage.half,
    this.danmakuSpeed = 1,
    this.danmakuMerge = DanmakuMerge.ten,
    this.danmakuWords = const [],
    this.preload = true,
    this.androidEngine = AndroidPlayerEngine.exoplayer,
    this.playerEngine = PlayerEngine.mpv,
    this.televisionDecoder = TelevisionDecoder.optimized,
    this.bufferMode = BufferMode.large,
    this.preopen,
    this.doubleTapSeek = true,
    this.swipeLevels = true,
    this.swipeEpisodes = false,
    this.progressLine = true,
    this.showClock = true,
    this.showNetworkSpeed = true,
    this.autoHideControls = true,
    this.portraitTapControls = true,
    this.hideSystemBars = true,
    this.portraitStyleForWide = false,
    this.directPlay = false,
    this.autoPictureInPicture = false,
    this.backgroundPlayback = false,
    this.keepPlayingOnExit = false,
    this.skipIntroSeconds = 0,
    this.skipOutroSeconds = 0,
    this.volumeBoost = false,
    this.videoFit = VideoFit.auto,
    this.desktopBindings = const DesktopPlayerBindings(),
    this.diagnosticLogging = true,
    this.resolveRetry = true,
    this.danmakuBlockEnabled = true,
    this.backgroundPlaybackSources = const [],
    this.keepPlayingOnExitSources = const [],
  });

  final double speed;
  final int quality;
  final bool autoAdvance;

  /// 看完自动推荐（无限流）：整部/整季看完后直接接着播
  /// 同类同风格的剧；关掉看完就停（有人不喜欢被接着播）。
  /// 存储键沿用 reserveRecommend，旧存档直接生效。
  final bool reserveRecommend;
  final PlaybackFailureMode failureMode;
  final bool danmaku;
  final double danmakuScale;
  final int danmakuColor;
  final double danmakuOpacity;
  final bool danmakuBold;
  final double danmakuStroke;
  final double danmakuShadow;
  final DanmakuCoverage danmakuCoverage;
  final double danmakuSpeed;
  final DanmakuMerge danmakuMerge;
  final double boostSpeed;

  String get boostLabel =>
      tr('{0} 倍速', [boostSpeed % 1 == 0 ? boostSpeed.toInt() : boostSpeed]);
  final List<String> danmakuWords;
  final bool preload;
  final AndroidPlayerEngine androidEngine;
  final PlayerEngine playerEngine;
  final TelevisionDecoder televisionDecoder;
  final BufferMode bufferMode;
  final bool? preopen;
  final bool doubleTapSeek;
  final bool swipeLevels;
  final bool swipeEpisodes;
  final bool progressLine;
  final bool showClock;
  final bool showNetworkSpeed;
  final bool autoHideControls;

  /// 竖屏全屏播放时底部播控只在点一下屏幕后短暂出现，不常驻。
  final bool portraitTapControls;
  final bool hideSystemBars;
  final bool portraitStyleForWide;
  final bool directPlay;
  final bool autoPictureInPicture;
  final bool backgroundPlayback;
  final bool keepPlayingOnExit;

  /// 全局默认片头/片尾跳过秒数，0=关；播放页按剧记忆优先。
  final int skipIntroSeconds;
  final int skipOutroSeconds;
  final bool volumeBoost;
  final VideoFit videoFit;
  final DesktopPlayerBindings desktopBindings;

  /// 诊断/代理日志总开关：关闭后内核不写 app.log、不记代理内存日志。
  final bool diagnosticLogging;

  /// 解析失败/持续缓冲时是否自动重试/换线一次。
  final bool resolveRetry;

  /// 是否屏蔽含屏蔽词的弹幕。
  final bool danmakuBlockEnabled;

  /// 允许后台播放的自定义模块 id 清单（空=全部）。
  final List<String> backgroundPlaybackSources;

  /// 退出后继续播放的自定义模块 id 清单（空=全部）。
  final List<String> keepPlayingOnExitSources;

  bool backgroundPlaybackAllowed(String source) =>
      backgroundPlaybackSources.isEmpty ||
      backgroundPlaybackSources.contains(source);

  bool keepPlayingOnExitFor(String source) =>
      keepPlayingOnExitSources.isEmpty ||
      keepPlayingOnExitSources.contains(source);

  bool preopens({required bool television}) => preopen ?? !television;

  PlaybackPreferences copyWith({
    double? speed,
    int? quality,
    bool? autoAdvance,
    bool? reserveRecommend,
    PlaybackFailureMode? failureMode,
    bool? danmaku,
    double? danmakuScale,
    int? danmakuColor,
    double? danmakuOpacity,
    bool? danmakuBold,
    double? danmakuStroke,
    double? danmakuShadow,
    DanmakuCoverage? danmakuCoverage,
    double? danmakuSpeed,
    DanmakuMerge? danmakuMerge,
    double? boostSpeed,
    List<String>? danmakuWords,
    bool? preload,
    AndroidPlayerEngine? androidEngine,
    PlayerEngine? playerEngine,
    TelevisionDecoder? televisionDecoder,
    BufferMode? bufferMode,
    bool? preopen,
    bool? doubleTapSeek,
    bool? swipeLevels,
    bool? swipeEpisodes,
    bool? progressLine,
    bool? showClock,
    bool? showNetworkSpeed,
    bool? autoHideControls,
    bool? portraitTapControls,
    bool? hideSystemBars,
    bool? portraitStyleForWide,
    bool? directPlay,
    bool? autoPictureInPicture,
    bool? backgroundPlayback,
    bool? keepPlayingOnExit,
    int? skipIntroSeconds,
    int? skipOutroSeconds,
    bool? volumeBoost,
    VideoFit? videoFit,
    DesktopPlayerBindings? desktopBindings,
    bool? diagnosticLogging,
    bool? resolveRetry,
    bool? danmakuBlockEnabled,
    List<String>? backgroundPlaybackSources,
    List<String>? keepPlayingOnExitSources,
  }) => PlaybackPreferences(
    speed: speed ?? this.speed,
    quality: quality ?? this.quality,
    autoAdvance: autoAdvance ?? this.autoAdvance,
    reserveRecommend: reserveRecommend ?? this.reserveRecommend,
    failureMode: failureMode ?? this.failureMode,
    danmaku: danmaku ?? this.danmaku,
    danmakuScale: danmakuScale ?? this.danmakuScale,
    danmakuColor: danmakuColor ?? this.danmakuColor,
    danmakuOpacity: danmakuOpacity ?? this.danmakuOpacity,
    danmakuBold: danmakuBold ?? this.danmakuBold,
    danmakuStroke: danmakuStroke ?? this.danmakuStroke,
    danmakuShadow: danmakuShadow ?? this.danmakuShadow,
    danmakuCoverage: danmakuCoverage ?? this.danmakuCoverage,
    danmakuSpeed: danmakuSpeed ?? this.danmakuSpeed,
    danmakuMerge: danmakuMerge ?? this.danmakuMerge,
    boostSpeed: boostSpeed ?? this.boostSpeed,
    danmakuWords: danmakuWords ?? this.danmakuWords,
    preload: preload ?? this.preload,
    androidEngine: androidEngine ?? this.androidEngine,
    playerEngine: playerEngine ?? this.playerEngine,
    televisionDecoder: televisionDecoder ?? this.televisionDecoder,
    bufferMode: bufferMode ?? this.bufferMode,
    preopen: preopen ?? this.preopen,
    doubleTapSeek: doubleTapSeek ?? this.doubleTapSeek,
    swipeLevels: swipeLevels ?? this.swipeLevels,
    swipeEpisodes: swipeEpisodes ?? this.swipeEpisodes,
    progressLine: progressLine ?? this.progressLine,
    showClock: showClock ?? this.showClock,
    showNetworkSpeed: showNetworkSpeed ?? this.showNetworkSpeed,
    autoHideControls: autoHideControls ?? this.autoHideControls,
    portraitTapControls: portraitTapControls ?? this.portraitTapControls,
    hideSystemBars: hideSystemBars ?? this.hideSystemBars,
    portraitStyleForWide: portraitStyleForWide ?? this.portraitStyleForWide,
    directPlay: directPlay ?? this.directPlay,
    autoPictureInPicture: autoPictureInPicture ?? this.autoPictureInPicture,
    backgroundPlayback: backgroundPlayback ?? this.backgroundPlayback,
    keepPlayingOnExit: keepPlayingOnExit ?? this.keepPlayingOnExit,
    skipIntroSeconds: skipIntroSeconds ?? this.skipIntroSeconds,
    skipOutroSeconds: skipOutroSeconds ?? this.skipOutroSeconds,
    volumeBoost: volumeBoost ?? this.volumeBoost,
    videoFit: videoFit ?? this.videoFit,
    desktopBindings: desktopBindings ?? this.desktopBindings,
    diagnosticLogging: diagnosticLogging ?? this.diagnosticLogging,
    resolveRetry: resolveRetry ?? this.resolveRetry,
    danmakuBlockEnabled: danmakuBlockEnabled ?? this.danmakuBlockEnabled,
    backgroundPlaybackSources:
        backgroundPlaybackSources ?? this.backgroundPlaybackSources,
    keepPlayingOnExitSources:
        keepPlayingOnExitSources ?? this.keepPlayingOnExitSources,
  );

  Map<String, dynamic> toJson() => {
    'speed': speed,
    'quality': quality,
    'autoAdvance': autoAdvance,
    if (!reserveRecommend) 'reserveRecommend': reserveRecommend,
    if (failureMode != PlaybackFailureMode.auto)
      'failureMode': failureMode.name,
    'danmaku': danmaku,
    'danmakuScale': danmakuScale,
    'danmakuColor': danmakuColor,
    'danmakuOpacity': danmakuOpacity,
    'danmakuBold': danmakuBold,
    'danmakuStroke': danmakuStroke,
    'danmakuShadow': danmakuShadow,
    'danmakuCoverage': danmakuCoverage.name,
    'danmakuSpeed': danmakuSpeed,
    'danmakuMerge': danmakuMerge.name,
    'boostSpeed': boostSpeed,
    'danmakuWords': danmakuWords,
    'preload': preload,
    if (androidEngine != AndroidPlayerEngine.exoplayer)
      'androidEngine': androidEngine.name,
    if (playerEngine != PlayerEngine.mpv) 'playerEngine': playerEngine.name,
    'televisionDecoder': televisionDecoder.name,
    'bufferMode': bufferMode.name,
    if (preopen != null) 'preopen': preopen,
    'doubleTapSeek': doubleTapSeek,
    'swipeLevels': swipeLevels,
    'swipeEpisodes': swipeEpisodes,
    'progressLine': progressLine,
    'showClock': showClock,
    'showNetworkSpeed': showNetworkSpeed,
    'autoHideControls': autoHideControls,
    'portraitTapControls': portraitTapControls,
    'hideSystemBars': hideSystemBars,
    'portraitStyleForWide': portraitStyleForWide,
    'directPlay': directPlay,
    'autoPictureInPicture': autoPictureInPicture,
    'backgroundPlayback': backgroundPlayback,
    if (keepPlayingOnExit) 'keepPlayingOnExit': keepPlayingOnExit,
    if (skipIntroSeconds > 0) 'skipIntroSeconds': skipIntroSeconds,
    if (skipOutroSeconds > 0) 'skipOutroSeconds': skipOutroSeconds,
    if (volumeBoost) 'volumeBoost': volumeBoost,
    if (!diagnosticLogging) 'diagnosticLogging': diagnosticLogging,
    if (!resolveRetry) 'resolveRetry': resolveRetry,
    if (!danmakuBlockEnabled) 'danmakuBlockEnabled': danmakuBlockEnabled,
    if (backgroundPlaybackSources.isNotEmpty)
      'backgroundPlaybackSources': backgroundPlaybackSources,
    if (keepPlayingOnExitSources.isNotEmpty)
      'keepPlayingOnExitSources': keepPlayingOnExitSources,
    'videoFit': videoFit.name,
    if (!desktopBindings.isDefault) 'desktopBindings': desktopBindings.toJson(),
  };

  factory PlaybackPreferences.fromJson(Map<String, dynamic> value) {
    // 逐字段容错：一个字段类型损坏只回该字段默认，
    // 不能让整表播放偏好被上层 catch 后全部重置。
    double numOr(String key, double fallback) {
      final raw = value[key];
      return raw is num && raw.isFinite ? raw.toDouble() : fallback;
    }

    bool boolOr(String key, bool fallback) =>
        value[key] is bool ? value[key] as bool : fallback;
    final speed = numOr('speed', 1);
    final qualityRaw = value['quality'];
    final quality = qualityRaw is num && qualityRaw.isFinite
        ? qualityRaw.toInt()
        : 0;
    final boostSpeed = numOr('boostSpeed', 2);
    final autoAdvance = boolOr('autoAdvance', true);
    final danmaku = boolOr('danmaku', true);
    final preload = boolOr('preload', true);
    final danmakuScale = numOr('danmakuScale', 1);
    final danmakuColor = value['danmakuColor'] is int
        ? value['danmakuColor'] as int
        : 0xFFFFFFFF;
    if (speed < customSpeedMin ||
        speed > customSpeedMax ||
        quality < 0 ||
        quality > 4320) {
      throw FormatException(tr('播放偏好无效'));
    }
    return PlaybackPreferences(
      speed: clampCustomSpeed(speed),
      boostSpeed: boostSpeeds.contains(boostSpeed) ? boostSpeed : 2,
      quality: quality,
      autoAdvance: autoAdvance,
      reserveRecommend: boolOr('reserveRecommend', true),
      failureMode:
          PlaybackFailureMode.values.asNameMap()[value['failureMode']] ??
          PlaybackFailureMode.auto,
      danmaku: danmaku,
      danmakuScale: danmakuScale.clamp(danmakuScaleMin, danmakuScaleMax),
      danmakuColor: danmakuColors.contains(danmakuColor)
          ? danmakuColor
          : 0xFFFFFFFF,
      danmakuOpacity: numOr('danmakuOpacity', 1).clamp(0.1, 1.0),
      danmakuBold: boolOr('danmakuBold', true),
      danmakuStroke: numOr(
        'danmakuStroke',
        0,
      ).clamp(danmakuStrokeMin, danmakuStrokeMax),
      danmakuShadow: numOr(
        'danmakuShadow',
        3,
      ).clamp(danmakuShadowMin, danmakuShadowMax),
      danmakuCoverage:
          DanmakuCoverage.values.asNameMap()[value['danmakuCoverage']] ??
          DanmakuCoverage.half,
      danmakuSpeed: numOr(
        'danmakuSpeed',
        1,
      ).clamp(danmakuSpeedMin, danmakuSpeedMax),
      danmakuMerge:
          DanmakuMerge.values.asNameMap()[value['danmakuMerge']] ??
          DanmakuMerge.ten,
      danmakuWords: normalizeDanmakuWords(value['danmakuWords']),
      preload: preload,
      androidEngine:
          AndroidPlayerEngine.values.asNameMap()[value['androidEngine']] ??
          AndroidPlayerEngine.exoplayer,
      playerEngine:
          PlayerEngine.values.asNameMap()[value['playerEngine']] ??
          PlayerEngine.mpv,
      bufferMode:
          BufferMode.values.asNameMap()[value['bufferMode']] ?? BufferMode.large,
      televisionDecoder:
          TelevisionDecoder.values.asNameMap()[value['televisionDecoder']] ??
          TelevisionDecoder.optimized,
      preopen: value['preopen'] is bool ? value['preopen'] as bool : null,
      doubleTapSeek: boolOr('doubleTapSeek', true),
      swipeLevels: boolOr('swipeLevels', true),
      swipeEpisodes: boolOr('swipeEpisodes', false),
      progressLine: boolOr('progressLine', true),
      showClock: boolOr('showClock', true),
      showNetworkSpeed: boolOr('showNetworkSpeed', true),
      autoHideControls: boolOr('autoHideControls', true),
      portraitTapControls: boolOr('portraitTapControls', true),
      hideSystemBars: boolOr('hideSystemBars', true),
      portraitStyleForWide: boolOr('portraitStyleForWide', false),
      directPlay: boolOr('directPlay', false),
      autoPictureInPicture: boolOr('autoPictureInPicture', false),
      backgroundPlayback: boolOr('backgroundPlayback', false),
      keepPlayingOnExit: boolOr('keepPlayingOnExit', false),
      skipIntroSeconds: clampSkipSeconds(
        value['skipIntroSeconds'] is num
            ? value['skipIntroSeconds'] as num
            : null,
      ),
      skipOutroSeconds: clampSkipSeconds(
        value['skipOutroSeconds'] is num
            ? value['skipOutroSeconds'] as num
            : null,
      ),
      volumeBoost: boolOr('volumeBoost', false),
      diagnosticLogging: boolOr('diagnosticLogging', true),
      resolveRetry: boolOr('resolveRetry', true),
      danmakuBlockEnabled: boolOr('danmakuBlockEnabled', true),
      backgroundPlaybackSources: (value['backgroundPlaybackSources'] is List)
          ? (value['backgroundPlaybackSources'] as List)
              .whereType<String>()
              .toList()
          : const [],
      keepPlayingOnExitSources: (value['keepPlayingOnExitSources'] is List)
          ? (value['keepPlayingOnExitSources'] as List)
              .whereType<String>()
              .toList()
          : const [],
      videoFit: VideoFit.values.asNameMap()[value['videoFit']] ?? VideoFit.auto,
      desktopBindings: DesktopPlayerBindings.fromJson(value['desktopBindings']),
    );
  }
}

List<String> normalizeDanmakuWords(Object? value) {
  if (value is! List) return const [];
  final words = <String>[];
  final keys = <String>{};
  for (final entry in value) {
    if (entry is! String) continue;
    final word = entry.trim();
    if (word.length > danmakuWordLength) continue;
    final key = normalizedSearchText(word);
    if (key.isEmpty || !keys.add(key)) continue;
    words.add(word);
    if (words.length >= danmakuWordLimit) break;
  }
  return List.unmodifiable(words);
}
