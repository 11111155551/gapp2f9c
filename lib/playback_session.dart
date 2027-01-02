import 'dart:async';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import 'aggregate_search.dart';
import 'android_exo_player.dart';
import 'app_language.dart';
import 'core_bridge.dart';
import 'danmaku_controller.dart';
import 'danmaku_style.dart';
import 'direct_playback.dart';
import 'diary_service.dart';
import 'follow_state.dart';
import 'ios_av_player.dart';
import 'ios_mpv_profile.dart';
import 'ios_mpv_queue_player.dart';
import 'local_store.dart';
import 'media_controls.dart';
import 'module_auth.dart';
import 'models.dart';
import 'proxy_agent.dart';
import 'playback_loader.dart';
import 'playback_preferences.dart';
import 'playback_preloader.dart';
import 'playback_recovery.dart';
import 'playback_skip.dart';

final _mpvHardwareLog = RegExp(
  r'hwdec|videotoolbox|hardware decod|software decoding|CVOpenGLESTexture',
  caseSensitive: false,
);

/// ffmpeg/mpv 打开流阶段的网络与协议错误关键词。
/// 之前只放行硬件解码日志，回环取流失败时 ffmpeg 的连接拒绝/协议
/// 白名单/HTTP 状态码报错被一并过滤，真机日志看不到真实失败原因。
final _mpvNetErrorLog = RegExp(
  r'protocol|whitelist|connection|refused|reset by peer|server returned|'
  r'404|416|502|503|eof|read error|open failed|failed to|'
  r'unable to|invalid (header|format)|demuxer|stream error|no route',
  caseSensitive: false,
);

Size? videoDisplaySize(VideoParams parameters) {
  final width = (parameters.dw ?? 0) > 0 ? parameters.dw! : parameters.w ?? 0;
  final height = (parameters.dh ?? 0) > 0 ? parameters.dh! : parameters.h ?? 0;
  if (width <= 0 || height <= 0) return null;
  final rotation = (parameters.rotate ?? 0) % 180;
  return rotation == 90
      ? Size(height.toDouble(), width.toDouble())
      : Size(width.toDouble(), height.toDouble());
}

bool _hasVideoTrack(Tracks tracks) => tracks.video.any(
  (track) =>
      track.id != 'auto' &&
      track.id != 'no' &&
      track.albumart != true &&
      track.image != true,
);

bool audioOnly(Tracks tracks) {
  bool real(String id) => id != 'auto' && id != 'no';
  return tracks.audio.any((track) => real(track.id)) && !_hasVideoTrack(tracks);
}

final _diagnosticAddress = RegExp(r'[a-z]+://\S+', caseSensitive: false);

/// 模块的报错文案里出现这些词，说明卡在登录或人机验证上，重试是没用的。
bool _needsBrowserVerify(String message) {
  final text = message.toLowerCase();
  return text.contains('验证') ||
      text.contains('登录用户') ||
      text.contains('cloudflare') ||
      text.contains('cf_clearance') ||
      text.contains('cf_challenge');
}

String _diagnostic(Object error) {
  final text = error.toString().replaceAll(_diagnosticAddress, '[地址]');
  return text.length > 300 ? text.substring(0, 300) : text;
}

String _diagnosticPlaybackTarget(String? address) {
  if (address == null || address.isEmpty) return 'unknown';
  final uri = Uri.tryParse(address);
  if (uri == null) return 'unknown';
  if (uri.scheme == 'file') return 'local_file';
  if (!const {'http', 'https', 'tcp', 'tls'}.contains(uri.scheme)) {
    return 'unknown';
  }
  final host = uri.host;
  if (host.isEmpty) return 'unknown';
  if (host.toLowerCase() == 'localhost' ||
      InternetAddress.tryParse(host)?.isLoopback == true) {
    return 'loopback port=${uri.port}';
  }
  return 'remote';
}

class PlaybackSession extends ChangeNotifier {
  PlaybackSession({
    required this.repository,
    required this.store,
    required this.detail,
    required this._player,
    this._standby,
    this._nativeFallback,
    required int index,
    double position = 0,
    bool autoplay = true,
    this.preview = false,
  }) : _engaged = autoplay,
       _index = index,
       _epoch = store.profileEpoch {
    final preferences = store.playbackPreferences;
    _speed = preferences.speed;
    _quality = preferences.quality;
    _danmakuEnabled = preferences.danmaku;
    _videoFit = preferences.videoFit;
    _unmutedVolume = clampVolume(
      store.playerVolume,
      boost: preferences.volumeBoost,
    ).clamp(1.0, volumeBoostMax);
    _applyVolume(_unmutedVolume);
    _loader = PlaybackLoader(repository);
    _preloader = PlaybackPreloader(repository, isIncognito: store.isIncognito)
      ..addListener(_prime);
    danmaku = DanmakuController(repository)
      ..setEnabled(_danmakuEnabled)
      ..setMergeWindow(preferences.danmakuMerge)
      ..setBlockedWords(preferences.danmakuWords);
    store.addListener(_accessChanged);
    store.addListener(_syncDanmakuOptions);
    store.addListener(_syncVolumeBoost);
    store.addListener(_syncMedia);
    if (Platform.isIOS && !kReleaseMode) {
      for (final target in [_player, ?_standby]) {
        _mpvLogSubscriptions.add(
          target.stream.log.listen((log) => _logMpvHardware(target, log)),
        );
      }
    }
    _bind();
    _saveTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => saveProgress(quiet: true),
    );
    if (Platform.isMacOS || Platform.isLinux) _exitTrackedSessions.add(this);
    unawaited(play(index, position: position, playWhenReady: autoplay));
  }

  static final _exitTrackedSessions = <PlaybackSession>{};
  Future<void>? _disposal;

  static Future<void> disposeForAppExit() async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (_exitTrackedSessions.isNotEmpty) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      try {
        await Future.wait([
          for (final session in _exitTrackedSessions.toList())
            session._disposeForAppExit().catchError((Object _) {}),
        ]).timeout(remaining);
      } on TimeoutException {
        break;
      }
    }
  }

  void _bind() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    final size = videoDisplaySize(player.state.videoParams);
    if (size != null) _videoSize = size;
    _audioDetected = audioOnly(player.state.tracks);
    _buffering(player.state.buffering);
    final stream = player.stream;
    final queue = _queuePlayer;
    _subscriptions.addAll([
      if (queue != null) queue.onQueueTransition.listen(_handleQueueTransition),
      stream.error.listen(_playerError),
      stream.completed.listen((completed) {
        _syncHealthTimer();
        _completed(completed);
      }),
      stream.position.listen((position) {
        if (!_closed && _openedIndex == _index && position > Duration.zero) {
          if (!_isUnexpectedPositionDrop(position)) {
            _resumePosition = position.inMilliseconds / 1000;
          }
          _checkSkip();
          final session = _plan?.session;
          if (session != null &&
              session.isNotEmpty &&
              session != _videoOutputSession &&
              position >= const Duration(seconds: 2)) {
            unawaited(_logVideoOutput(player.state.videoParams));
          }
        }
        _checkFirstFrame();
        _sync();
      }),
      stream.playing.listen((playing) {
        if (!playing) {
          endBoost();
          _networkSpeed = 0;
        }
        _checkFirstFrame();
        _sync();
      }),
      stream.buffering.listen((buffering) {
        _buffering(buffering);
        _sync();
      }),
      stream.buffer.listen((_) => _syncPreload()),
      for (final changes in [stream.duration, stream.rate])
        changes.listen((_) {
          _checkSkip();
          _sync();
        }),
      stream.tracks.listen((tracks) {
        final next = _hasVideoTrack(tracks)
            ? false
            : audioOnly(tracks)
            ? true
            : _audioDetected;
        if (next == _audioDetected) return;
        _audioDetected = next;
        _notify();
      }),
      stream.videoParams.listen((parameters) {
        final size = videoDisplaySize(parameters);
        if (size == null || _closed) return;
        _videoSize = size;
        _audioDetected = false;
        _notify();
        unawaited(_logVideoOutput(parameters));
      }),
    ]);
  }

  int? _networkSpeed;
  bool _speedReading = false;
  Duration? _speedResumeAt;
  DateTime? _speedResumeDeadline;

  // 起播诊断：点播放到首个画面帧的耗时、路由标签、流量采样。
  DateTime? _playStartedAt;
  DateTime? _resolvedAt;
  DateTime? _openReturnedAt;
  DateTime? _firstFrameAt;
  String _diagRouteLabel = '';
  String _diagProxyNode = '';
  int? _lastProxyUp, _lastProxyDown, _lastDirectUp, _lastDirectDown;
  DateTime? _lastTrafficAt;
  String _diagTrafficLine = '';

  void _holdNetworkSpeed() {
    _speedResumeAt = player.state.position;
    _speedResumeDeadline = DateTime.now().add(const Duration(seconds: 15));
  }

  final _mpvLogSubscriptions = <StreamSubscription<PlayerLog>>[];
  String _videoOutputSession = '';

  bool get incognito => store.isIncognito(detail.drama.source);

  void _diary(String message) {
    if (!incognito) DiaryService.add(message);
  }

  Future<void> _recordVideoDiagnostic(String message) {
    if (incognito) return Future<void>.value();
    return repository.recordVideoDiagnostic(
      message,
      source: detail.drama.source,
    );
  }

  void _logMpvHardware(Player target, PlayerLog log) {
    final message = log.text.trim();
    final hw = _mpvHardwareLog.hasMatch(log.prefix) ||
        _mpvHardwareLog.hasMatch(message);
    final netErr = _mpvNetErrorLog.hasMatch(log.prefix) ||
        _mpvNetErrorLog.hasMatch(message);
    if (_closed || (!hw && !netErr)) {
      return;
    }
    final role = identical(target, _player) ? 'active' : 'standby';
    unawaited(
      _recordVideoDiagnostic(
        'mpv player=$role [${log.prefix}/${log.level}] $message',
      ),
    );
  }

  Future<void> _logVideoOutput(VideoParams parameters) async {
    final platform = player.platform;
    if (!player.state.playing ||
        player.state.buffering ||
        player.state.position < const Duration(seconds: 2)) {
      return;
    }
    final session = _plan?.session ?? '';
    if (session.isEmpty || session == _videoOutputSession) return;
    if (platform is SeamlessQueuePlayer && platform is! NativePlayer) {
      final queue = platform as SeamlessQueuePlayer;
      _videoOutputSession = session;
      final info = await queue.videoDiagnostics().catchError(
        (Object _) => null,
      );
      if (_closed || _plan?.session != session || player.platform != platform) {
        return;
      }
      if (info != null) {
        final plan = _plan;
        await _recordVideoDiagnostic(
          'backend=${info['backend']} software=${info['software']} '
          'low_memory=${info['lowMemory']} session=$session '
          'decrypt=${plan?.decryptedUrl.isNotEmpty ?? false} '
          'local=${plan?.local ?? false} '
          'video=${info['videoCodec']} audio=${info['audioCodec']} '
          'fps=${info['fps']} size=${info['width']}x${info['height']} '
          'rendered=${info['renderedFrames']} '
          'dropped=${info['droppedFrames']} '
          'vTracks=${info['videoTracks']} aTracks=${info['audioTracks']} '
          'itemStatus=${info['itemStatus']} itemError=${info['itemError']} '
          'frames=${info['framesPumped']} copied=${info['copiedCount']} '
          'buf=${info['lastBufferW']}x${info['lastBufferH']} fmt=${info['bufferFormat']} '
          'luma=${info['avgLuma']} bright=${info['brightRatio']} '
          'airPlay=${info['externalActive']} '
          'allows=${info['allowsExternal']} protected=${info['protectedContent']} '
          'obscured=${info['obscured']} host=${info['hostSize']} '
          'hostAttached=${info['hostAttached']} layerInTree=${info['layerInTree']} '
          'ready=${info['readyForDisplay']} bufFull=${info['bufferFull']} '
          'layerFrame=${info['layerFrame']} sessionActive=${info['sessionActive']} '
          'instance=${info['instanceId']} req=${info['requestedPlayerId']} '
          'registry=${info['registryCount']} ids=${info['registryIds']} '
          'sessionError=${info['sessionError']} route=${info['outputRoute']} '
          'pip=${info['pipSupported']}/${info['pipPossible']}/${info['pipActive']} '
          'cat=${info['sessionCategory']} mode=${info['sessionMode']} policy=${info['sessionPolicy']} '
          'url=${info['assetUrl']}',
        );
      }
      return;
    }
    if (platform is! NativePlayer) return;
    _videoOutputSession = session;
    final decoder = store.playbackPreferences.televisionDecoder.name;
    final values = <String, String>{};
    for (final name in [
      'hwdec',
      'hwdec-current',
      'current-vo',
      'video-codec',
      'container-fps',
    ]) {
      try {
        final value = await platform.getProperty(name);
        values[name] = value.isEmpty ? 'unavailable' : value;
      } catch (error) {
        values[name] = tr('读取失败({0})', [error.runtimeType]);
      }
      if (_closed || _plan?.session != session || player.platform != platform) {
        return;
      }
    }
    await _recordVideoDiagnostic(
      'decoder=$decoder session=$session hwdec=${values['hwdec-current']} '
      'hwdec_option=${values['hwdec']} '
      'vo=${values['current-vo']} codec=${values['video-codec']} '
      'fps=${values['container-fps']} format=${parameters.pixelformat} '
      'hw_format=${parameters.hwPixelformat} size=${parameters.w}x${parameters.h}',
    );
  }

  final AppRepository repository;
  final LocalStore store;
  DramaDetail detail;

  /// 刷一刷预览：不写观看历史、不自动连播/预载下一集、
  /// 失败不自动换线换站（会变成别的剧），播完回调 [onPreviewEnded]
  /// 由刷一刷切到下一条。
  final bool preview;
  VoidCallback? onPreviewEnded;

  /// 已真正开始播放（非预开）：CurrentPlayback 只认 engaged 会话，
  /// 预开/预览句柄不能抢占停靠会话的指令目标。
  bool get engaged => _engaged;

  /// start() 时回调（句柄据此注册 CurrentPlayback）；预开句柄
  /// 创建时不注册，用户真正点播才注册。
  VoidCallback? onEngaged;

  /// 原生内核（ExoPlayer）失败自动回退到 mpv 时回调，
  /// 参数：原内核标签、失败原因。UI 据此弹一次性提示。
  void Function(String engine, String reason)? onEngineFellBack;

  bool get _autoAdvance => !preview && store.playbackPreferences.autoAdvance;
  Player _player;
  Player? _standby;
  final Player Function()? _nativeFallback;
  bool _engineFellBack = false;
  late final DanmakuController danmaku;
  late final PlaybackLoader _loader;
  late final PlaybackPreloader _preloader;
  final _recovery = PlaybackRecovery();

  /// 本集已自动试过的线路 id：失败自动换线防死循环，换集/手动
  /// 换线时清空。
  final _triedLines = <String>{};

  /// 本集已自动试过的站点 id：失败自动换站防来回跳，换集/手动
  /// 换线/重试时清空。
  final _triedSources = <String>{};
  bool _switchingSource = false;
  Object? _switchSourceOwner;

  PlaybackFailureMode get _failureMode =>
      preview ? PlaybackFailureMode.off : store.playbackPreferences.failureMode;
  final _health = PlaybackHealth();
  bool _spiderDiagReadPending = false;
  final int _epoch;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  Timer? _saveTimer;
  Timer? _healthTimer;
  Timer? _errorTimer;
  Timer? _boostTimer;
  Timer? _stallTimer;
  Timer? _volumeTimer;
  Timer? _sleepTimer;
  Timer? _standbyIdleTimer;
  Timer? _resumeTimer;
  Timer? _seekWatchdog;
  Timer? _diagTimer;
  Timer? _readyPlayTimer;
  StreamSubscription<Tracks>? _readyPlaySub;
  StreamSubscription<VideoParams>? _readyPlayParamsSub;
  bool _readyHasTrack = false;
  bool _readyHasParams = false;
  DateTime? _diagLoggedAt;
  bool _diagBuffering = false;
  bool _diagPlaying = false;
  DateTime? _pausedSince;
  DateTime? _sleepAt;
  int _sleepMinutes = 0;
  bool _sleepAtEpisodeEnd = false;
  bool _advancingSeason = false;
  Future<void> _operations = Future<void>.value();
  Future<void> _rates = Future<void>.value();
  Future<void> _speedWrites = Future<void>.value();
  int _index;
  int _openedIndex = -1;
  int _generation = 0;
  int? _openingVideoGeneration;
  String _preloadDecision = '';
  DramaDetail? _nextSeasonDetail;
  bool _nextSeasonLoading = false;
  DateTime _queueRetryAt = DateTime(2000);
  int _seekSequence = 0;
  bool _loading = true;
  bool _online = false;
  bool _localFailure = false;
  bool _loginRequired = false;
  /// 模块说「要人机验证/浏览器验证」时为真：这时候重试没用，得让用户去验证页。
  bool _verifyRequired = false;
  bool _closed = false;
  bool _acceptErrors = false;
  bool _foreground = true;
  bool _visible = true;
  bool _docked = false;

  /// 听剧模式：只留声音。强制走音频页、关视频轨省解码，
  /// 且不依赖全局后台播放开关即可锁屏/后台继续。
  bool _listenOnly = false;
  bool _playIntent = true;
  bool _pendingError = false;
  bool _boosting = false;
  bool _boostLocked = false;
  bool _locked = false;
  bool _engaged;
  bool _staleAudio = false;
  bool _audioDetected = false;
  bool _skipIntroDone = false;
  bool _skipOutroDone = false;

  /// 本集以续播点打开、尚未判定续播点是否已在片尾区间。
  bool _outroResumeCheckPending = false;
  bool _stalled = false;
  String _loadingMessage = tr('正在准备播放');
  String? _error;
  String? _fallbackNote;
  String? _fallbackEngineLabel;
  String? _saveWarning;
  String? _savedProgressKey;
  bool _savedQuietly = false;
  PlaybackPlan? _plan;
  PlaybackPlan? _standbyPlan;
  int _standbyIndex = -1;
  String _standbySeasonId = '';
  bool _standbyOpen = false;
  DateTime _standbyAt = DateTime(2000);
  PlaybackPlan? _queuedPlan;
  int _queuedIndex = -1;

  /// 队列里排的是下一季首集时，它的整季详情；切过去时整表换成新季，
  /// 这样跨季与同季切集一样无缝，后续集数/选集也都是新季的。
  DramaDetail? _queuedSeasonDetail;
  String _queuedTag = '';
  DateTime _queuedAt = DateTime(2000);
  int _queueSequence = 0;

  SeamlessQueuePlayer? get _queuePlayer => switch (_player.platform) {
    final SeamlessQueuePlayer queue => queue,
    _ => null,
  };

  bool get _canFallbackEngine =>
      !_engineFellBack && _nativeFallback != null && _queuePlayer != null;

  String _mediaUrl(Player target, PlaybackPlan plan) {
    if (target.platform is SeamlessQueuePlayer &&
        target.platform is! NativePlayer) {
      // 系统播放器（AvPlayer）喂流优先用局域网起源地址：AirPlay 接收器要按
      // AVPlayerItem 的 URL 自己拉分片，回环 127.0.0.1 投影访问不到，只能出声；
      // 局域网起源本机与投影都可达。公网直链其次，回环明文地址最后兜底。
      if (plan.lanUrl.isNotEmpty) return plan.lanUrl;
      if (plan.directRawUrl.isNotEmpty) return plan.directRawUrl;
      return plan.decryptedOrRawUrl;
    }
    return plan.url;
  }

  /// 系统 AVPlayer 原生不支持的直播容器（flv / 直播流），回落 mpv 本机播放。
  bool _isUnsupportedAvLive(PlaybackPlan plan) {
    final probe =
        '${plan.decryptedOrRawUrl} ${plan.rawUrl}'.toLowerCase();
    return plan.live ||
        probe.contains('.flv') ||
        probe.contains('/live/');
  }
  double _openedAt = 0;
  double _speed = 1;
  int _quality = 0;

  /// 本会话刚改过倍速/画质且尚未落盘：落盘前保存其他偏好时
  /// 以会话值为准；其余时候以设置页的默认值准，避免活会话
  /// 把设置页新改的默认倍速/画质写回旧值。
  bool _speedDirty = false;
  bool _qualityDirty = false;
  bool _danmakuEnabled = true;
  Size? _videoSize;
  VideoFit _videoFit = VideoFit.auto;
  double _resumePosition = 0;
  DateTime? _seekAllowDropUntil;
  double _unmutedVolume = 100;
  final _volumeMaxReady = <Player>{};

  Player get player => _player;

  // 下一季首集预开在 standby 时 _standbyIndex==0，但它不是本季
  // 第 1 集：对外暴露与 swap 都必须核对季 id，否则手动点本季
  // 第 1 集会把下一季内容当本季播、UI 也会错显 standby 画面。
  bool get _standbyIsCurrentSeason =>
      _standbyOpen && _standbySeasonId == detail.drama.id;
  Player? get standby => _standbyIsCurrentSeason ? _standby : null;
  int get standbyIndex => _standbyIsCurrentSeason ? _standbyIndex : -1;
  int get index => _index;
  Episode get episode => detail.episodes[_index];
  bool get loading => _loading;
  String get loadingMessage => _loadingMessage;
  String? get error => _error;
  /// 原生内核失败自动回退 mpv 后的界面提示文案（未回退为 null）。
  String? get fallbackNote => _fallbackNote;
  /// 实际正在使用的内核标签：avplayer / exoplayer / mpv。
  String get activeEngineLabel => _fallbackEngineLabel != null
      ? 'mpv'
      : _player.platform is IOSAvPlayer
          ? 'avplayer'
          : _player.platform is AndroidExoPlayer
              ? 'exoplayer'
              : 'mpv';
  bool get localFailure => _localFailure;
  bool get loginRequired => _loginRequired;

  /// 当前队列播放器的诊断快照（AVPlayer/ExoPlayer 有实现；mpv 返回 null）。
  Future<Map<String, Object?>?> currentDiagnostics() async {
    final queue = _queuePlayer;
    if (queue == null) return null;
    try {
      return await queue.videoDiagnostics();
    } catch (_) {
      return null;
    }
  }

  bool get verifyRequired => _verifyRequired;
  String? get saveWarning => _saveWarning;
  bool get ready => !_loading && _error == null;
  @visibleForTesting
  bool get healthTimerActive => _healthTimer?.isActive ?? false;
  int get videoGeneration => _generation;
  bool get openingVideo => _openingVideoGeneration == _generation;
  bool get videoOpened {
    final platform = player.platform;
    return ready &&
        _openedIndex == _index &&
        !(platform is IOSMpvQueuePlayer &&
            (platform.awaitingQueuedPosition ||
                platform.hasQueuedNext &&
                    _isUnexpectedPositionDrop(player.state.position)));
  }

  bool get stalled => _stalled;

  bool get paused => !_playIntent;
  bool get boosting => _boosting;
  bool get boostLocked => _boostLocked;
  bool get locked => _locked;
  Size? get videoSize => _videoSize;
  double get aspectRatio => switch (_videoSize) {
    final size? => size.width / size.height,
    null => 9 / 16,
  };
  bool get aspectKnown => _videoSize != null;
  bool get audio => _listenOnly || episode.audio || _audioDetected;
  bool get listenOnly => _listenOnly;

  /// 开关听剧模式。开启后播放页切到音频页，后台/锁屏继续播，
  /// 退出播放页保留到后台小条；关闭恢复正常视频播放。
  void setListenOnly(bool value) {
    if (_closed || _listenOnly == value) return;
    _listenOnly = value;
    _syncVideoVisibility();
    _sync();
    _notify();
  }

  VideoFit get videoFit => _videoFit;
  double get speed => _speed;
  DateTime? get sleepAt => _sleepAt;
  int get sleepMinutes => _sleepMinutes;
  bool get sleepAtEpisodeEnd => _sleepAtEpisodeEnd;
  int get quality => _quality;
  bool get local => _plan?.local == true;
  bool get live => _plan?.live == true;

  /// 诊断/投屏归因：当前片走的播放链路。
  String get playbackRoute {
    final p = _plan;
    if (p == null) return '未知';
    if (p.decryptionKey.isNotEmpty) return '本机解密';
    if (p.directRawUrl.isNotEmpty) return '直连上游';
    final u = p.url;
    if (u.contains('127.0.0.1') || u.contains('localhost')) return '本机中转';
    return '上游直链';
  }

  bool get hasPlaybackKey => _plan?.decryptionKey.isNotEmpty == true;

  /// 可选清晰度：当前档不在本集档位表里时也补进去，
  /// 否则菜单里没有任何一项是选中态、看不出当前画质。
  List<int> get qualities {
    final available = _plan?.qualities ?? const <int>[];
    if (_quality <= 0 || available.contains(_quality)) return available;
    return [...available, _quality]..sort((a, b) => b.compareTo(a));
  }
  bool get danmakuSupported =>
      _plan?.hasDanmaku == true || SourceSite.byId(detail.drama.source).danmaku;
  bool get danmakuEnabled => _danmakuEnabled;
  bool get directPlayback => isDirectSource(detail.drama.source);

  /// 本剧片头/片尾：按剧记忆优先，否则用全局默认。
  SkipRule get skipRule =>
      SkipMemory(store.preferences).ruleOf(detail.drama) ??
      SkipRule(
        introSeconds: store.playbackPreferences.skipIntroSeconds,
        outroSeconds: store.playbackPreferences.skipOutroSeconds,
      );
  bool get skipRemembered =>
      SkipMemory(store.preferences).ruleOf(detail.drama) != null;
  bool get backgroundPlayback => _backgroundPlayback;
  bool get keepPlayingOnExit =>
      _listenOnly || store.playbackPreferences.keepPlayingOnExit;
  bool get volumeBoost => store.playbackPreferences.volumeBoost;
  double get volumeMax => volumeCap(boost: volumeBoost);
  bool get docked => _docked;
  bool get usable => _usable;
  PlaybackPreferences get preferences => _preferences;
  DanmakuStyle get danmakuStyle => DanmakuStyle.of(store.playbackPreferences);
  bool get hasPrevious => _index > 0;
  bool get hasNext => _index + 1 < detail.episodes.length;

  /// 本季没下一集但有可连播的下一季时，下一集入口仍可用（跨季连播）。
  bool get hasNextOrSeason => hasNext || detail.nextSeason != null;
  String get qualityLabel {
    final plan = _plan;
    if (plan != null && plan.local) {
      return plan.quality > 0 ? tr('本地 {0}P', [plan.quality]) : tr('本地');
    }
    if (_quality > 0) return '${_quality}P';
    return plan != null && plan.quality > 0
        ? tr('自动（{0}P）', [plan.quality])
        : tr('自动');
  }

  bool _isUnexpectedPositionDrop(Duration position) {
    if (_openedIndex != _index || _resumePosition < 15) return false;
    final allowUntil = _seekAllowDropUntil;
    if (allowUntil != null && DateTime.now().isBefore(allowUntil)) {
      return false;
    }
    return position.inMilliseconds / 1000 < _resumePosition - 10;
  }

  Duration _effectivePosition(Duration position) =>
      _isUnexpectedPositionDrop(position)
      ? Duration(milliseconds: (_resumePosition * 1000).round())
      : position;

  double get currentPosition =>
      _openedIndex == _index &&
          player.state.position > Duration.zero &&
          !_isUnexpectedPositionDrop(player.state.position)
      ? player.state.position.inMilliseconds / 1000
      : _resumePosition;

  bool get _usable => !_closed && store.profileEpoch == _epoch;
  bool _current(int ticket) => _usable && ticket == _generation;

  PlaybackPreferences get _preferences => store.playbackPreferences.copyWith(
    speed: _speedDirty ? _speed : store.playbackPreferences.speed,
    quality: _qualityDirty ? _quality : store.playbackPreferences.quality,
    danmaku: _danmakuEnabled,
    videoFit: _videoFit,
  );

  double get _rate => _boosting ? store.playbackPreferences.boostSpeed : _speed;

  void _buffering(bool buffering) {
    _stallTimer?.cancel();
    if (buffering) {
      _stallTimer = Timer(const Duration(milliseconds: 500), () {
        if (_closed || !player.state.buffering) return;
        _stalled = true;
        _notify();
      });
    } else if (_stalled) {
      _stalled = false;
      _notify();
    }
  }

  bool get _shouldMonitorHealth =>
      !_closed &&
      _acceptErrors &&
      _playIntent &&
      _foreground &&
      !_loading &&
      _error == null &&
      !player.state.completed;

  /// 播放诊断心跳：平稳播放每 5 秒一条，状态一变立刻一条，
  /// 卡缓冲时每秒一条。位置/缓冲/引擎/集数/线路全部带上，
  /// 出问题时能直接看出卡在哪一段。
  void _syncDiagTimer() {
    final active = !_closed && _playIntent && _error == null && !_loading;
    if (active) {
      _diagTimer ??= Timer.periodic(
        const Duration(seconds: 1),
        (_) => _diagTick(),
      );
    } else {
      _diagTimer?.cancel();
      _diagTimer = null;
      _diagLoggedAt = null;
    }
  }

  void _diagTick() {
    if (_closed) return;
    final state = player.state;
    final buffering = state.buffering;
    final playing = state.playing;
    final changed = buffering != _diagBuffering || playing != _diagPlaying;
    final now = DateTime.now();
    final last = _diagLoggedAt;
    if (!changed &&
        !buffering &&
        last != null &&
        now.difference(last) < const Duration(seconds: 5)) {
      return;
    }
    _diagBuffering = buffering;
    _diagPlaying = playing;
    _diagLoggedAt = now;
    final current = _plan;
    final position = state.position.inMilliseconds;
    final duration = state.duration.inMilliseconds;
    final buffer = state.buffer.inMilliseconds;
    final address = current?.decryptedUrl.isNotEmpty == true
        ? current!.decryptedUrl
        : current?.url ?? '';
    unawaited(() async {
      final speed = await networkSpeed();
      await _refreshProxyDiag();
      _recordVideoDiagnostic(
        'heartbeat 位置=${position}ms 时长=${duration}ms 缓冲=${buffer}ms '
        '剩余=${duration > 0 ? (duration - position) ~/ 1000 : 0}s '
        '播放=$playing 缓冲中=$buffering 完成=${state.completed} '
        '前台=$_foreground 引擎=$activeEngineLabel '
        '速度=${_rate.toStringAsFixed(2)}x 集=${_index + 1} '
        '线路=${(current?.routeIndex ?? 0) + 1}/${current?.routeCount ?? 0} '
        'host=${_diagHost(address)} 路由=$_diagRouteLabel 节点=$_diagProxyNode '
        '网速=${_fmtSpeed(speed)} ${_diagTrafficLine} '
        '错误=${_error ?? "none"}',
      );
    }());
  }

  void _syncHealthTimer() {
    if (_shouldMonitorHealth) {
      _healthTimer ??= Timer.periodic(
        const Duration(seconds: 1),
        (_) => _checkHealth(),
      );
    } else {
      _healthTimer?.cancel();
      _healthTimer = null;
      _health.reset();
    }
  }

  void _checkHealth() {
    if (!_shouldMonitorHealth) {
      _syncHealthTimer();
      return;
    }
    if (_health.stalled(
      position: player.state.position,
      playing:
          (player.state.playing || player.state.buffering) &&
          _playIntent &&
          !player.state.completed,
      foreground: _foreground,
      now: DateTime.now(),
      startup: _firstFrameAt == null,
    )) {
      _diary(
        '[Play] 停滞检测 位置=${player.state.position.inSeconds}s '
        '播放=${player.state.playing} 缓冲=${player.state.buffering}',
      );
      // 卡住时回读 Python 爬虫站点自带诊断，定位本地服务卡在模型/moov/分片哪一步。
      _readSpiderDiagTwice(detail.drama.source);
      unawaited(_recover('position_stalled_20s'));
    }
  }

  /// 卡住时回读两次站点脚本诊断：第一次立刻，间隔 3 秒第二次，
  /// 抓建会话/选档/moov 阶段的推进打点。防重入：上一轮未回读完不重挂。
  void _readSpiderDiagTwice(String source) {
    if (_spiderDiagReadPending || source.isEmpty) return;
    _spiderDiagReadPending = true;
    unawaited(() async {
      try {
        await repository.attachSpiderDiag(source);
        await Future.delayed(const Duration(seconds: 3));
        await repository.attachSpiderDiag(source);
      } catch (_) {
      } finally {
        _spiderDiagReadPending = false;
      }
    }());
  }

  void _notify() {
    if (_closed) return;
    _syncHealthTimer();
    _syncDiagTimer();
    notifyListeners();
    _syncMedia();
  }

  void _accessChanged() {
    if (_closed) return;
    if (store.profileEpoch != _epoch || store.locked) {
      _preloader.clear();
      _dropStandby();
      _dropQueuedNext();
      _playIntent = false;
      endBoost();
      unawaited(player.pause());
      _notify();
    }
    if (store.profileEpoch != _epoch ||
        store.locked ||
        !store.allowsSource(detail.drama.source)) {
      danmaku.setPlan(null);
    }
  }

  void _syncDanmakuOptions() {
    if (_closed) return;
    final preferences = store.playbackPreferences;
    danmaku.setMergeWindow(preferences.danmakuMerge);
    danmaku.setBlockedWords(preferences.danmakuWords);
    // 设置页的弹幕开关承诺与播放页同步：活会话（停靠小条/听剧）
    // 不能只认创建时的缓存值，否则关了还显示、且会话保存其他
    // 偏好时会把旧值写回去。
    if (preferences.danmaku != _danmakuEnabled) {
      _danmakuEnabled = preferences.danmaku;
      danmaku.setEnabled(_danmakuEnabled);
      _syncDanmaku();
      _notify();
    }
    // 自动连播/预加载偏好中途关闭时，立即丢弃已排队的下一集与预载，
    // 不能等播完才发现设置没生效（上游 e8c6928）。
    if (!preferences.preload) {
      _preloader.clear();
      _dropStandby();
      _dropQueuedNext();
    } else if (!preferences.autoAdvance) {
      _dropQueuedNext();
    }
    // 预开下一集中途明确关闭时，丢弃已预开的 standby 且不再预开；
    // preopen 为 null 是按设备默认，创建句柄时已决定，不在这里猜。
    if (preferences.preopen == false) _dropStandby();
  }

  void _sync() {
    _syncDanmaku();
    _syncPreload();
    _syncMedia();
  }

  bool get _backgroundPlayback =>
      _listenOnly || store.playbackPreferences.backgroundPlayback;

  bool get _videoHidden =>
      _listenOnly ||
      Platform.isIOS && (_docked || !_visible && _backgroundPlayback);

  void _syncMedia() {
    if (_closed) return;
    final controls = MediaControls.instance;
    if (preview || !_engaged || !_usable || store.locked) {
      controls.release(this);
      return;
    }
    if (!_playIntent && !controls.owns(this)) return;
    final state = player.state;
    final playing = _playIntent && state.playing;
    // 系统 AvPlayer 跑在 Flutter 平台视图里，media_kit 那套原生媒体信息不归它写；
    // 前台也上报 NowPlaying（视频类型 + 在播速率），系统路由/控制中心才认得出
    // 一个正在播的视频播放器，AirPlay 外部视频路由才有可挂的活跃会话。mpv/Exo
    // 维持原 track 路径，不覆盖各自原生层自管的媒体信息。
    final useUpdate = _backgroundPlayback || player.platform is IOSAvPlayer;
    if (!useUpdate) {
      controls.track(this, playing, _mediaCommand);
      return;
    }
    final opened = ready && _openedIndex == _index;
    controls.update(
      this,
      MediaState(
        title: detail.drama.title,
        subtitle: episode.title,
        artwork: repository.knownCover(detail.drama) ?? '',
        active: _playIntent && _error == null,
        playing: playing,
        position: opened ? state.position : Duration.zero,
        duration: opened ? state.duration : Duration.zero,
        rate: state.rate,
        hasPrevious: hasPrevious,
        // 系统媒体下一集走 next()，本季末集也要能跨季，不能只看 hasNext。
        hasNext: hasNextOrSeason,
      ),
      _mediaCommand,
    );
  }

  void _mediaCommand(MediaCommand command, Duration? position) {
    if (_closed) return;
    switch (command) {
      case MediaCommand.play:
        if (paused) togglePlayback();
      case MediaCommand.pause:
        _pause();
      case MediaCommand.toggle:
        if (paused) {
          togglePlayback();
        } else {
          _pause();
        }
      case MediaCommand.next:
        unawaited(next());
      case MediaCommand.previous:
        unawaited(previous());
      case MediaCommand.seek:
        if (position != null) unawaited(seekTo(position));
    }
  }

  void pause() => _pause();

  void _pause() {
    if (!_usable || !_playIntent) return;
    if (ready && player.state.playing) {
      togglePlayback();
      return;
    }
    _stop();
    _cancelResumeWatchdog();
    _pausedSince = DateTime.now();
    _notify();
  }

  void _syncDanmaku() {
    if (_closed) return;
    final state = player.state;
    danmaku.update(
      position: state.position,
      duration: state.duration,
      speed: state.rate,
      playing: state.playing && _playIntent && !state.completed,
      buffering: state.buffering,
      foreground: _foreground && !_docked,
      available:
          ready &&
          _openedIndex == _index &&
          _usable &&
          !store.locked &&
          store.allowsSource(detail.drama.source),
    );
  }

  /// 整集缓存/预载共用的稳定 cache key：剧 id + 集号 + 清晰度。
  /// 播放地址是带会话 token 的代理 URL，不能作缓存 key。
  String _cacheKey(Drama drama, Episode episode) =>
      'ep:${drama.id}:${episode.id.isNotEmpty ? episode.id : episode.number}:$_quality';

  Map<String, Object?> _mediaExtras(
    String tag,
    Drama drama,
    Episode episode, {
    PlaybackPlan? plan,
  }) => {
    'tag': tag,
    'cacheKey': _cacheKey(drama, episode),
    'preCache': store.playbackPreferences.preload,
    if (plan != null && plan.subtitles.isNotEmpty)
      'subtitles': [for (final subtitle in plan.subtitles) subtitle.toJson()],
  };

  Future<void> _applySubtitles(Player target, PlaybackPlan plan) async {
    if (target.platform is AndroidExoPlayer || plan.subtitles.isEmpty) return;
    final subtitle = plan.subtitles.first;
    try {
      await target.setSubtitleTrack(
        SubtitleTrack.uri(
          subtitle.url,
          title: subtitle.title.isEmpty ? null : subtitle.title,
          language: subtitle.language.isEmpty ? null : subtitle.language,
        ),
      );
    } catch (_) {}
  }

  /// 闸门暂时不满足时停排队，但不取消已在解析/预取的下一集：
  /// 取消会浪费已花的解析与流量，缓冲抖动时还会形成取消-重排循环。
  void _pausePreloadUnlessLoading() {
    if (!_preloader.loading) _preloader.pause();
  }

  void _syncPreload() {
    if (_closed || preview) return;
    // 直连播放无站源解析，下一集切集时直接构造计划，不预载。
    if (directPlayback) {
      _preloader.pause();
      return;
    }
    if (!store.playbackPreferences.preload) {
      _tracePreload('disabled');
      _preloader.clear();
      _dropStandby();
      _dropQueuedNext();
      return;
    }
    if (!_foreground ||
        !ready ||
        _openedIndex != _index ||
        !_usable ||
        !_engaged ||
        store.locked ||
        (!hasNext && detail.nextSeason == null)) {
      _tracePreload('ineligible');
      _preloader.pause();
      return;
    }
    final state = player.state;
    final duration = state.duration.inMilliseconds;
    final position = state.position.inMilliseconds;
    // 预加载闸门：进度达到 5% 才值得去解析并预取下一集，避免点开就退白耗
    // 流量与播放凭证；拖进度条到中后段自然满足，不再等累计播放时长。
    if (duration > 0 && position * 20 < duration) {
      _tracePreload('warmup');
      // 拖回 5% 以内也要停掉已排的预载，不能只挡新排队、
      // 让旧的继续解析预取。已备好的槽位保留（pause 不清槽）。
      _preloader.pause();
      return;
    }
    final ahead = state.buffer.inMilliseconds - position;
    final localReady = !state.buffering && !state.completed;
    // 参考 FongMi 播满 15 秒准备下一集；但短剧一集常只有 30-90 秒，
    // 等满 15 秒再解析+预取，慢站源赶不上片尾，切集就要加载。
    // 短集按片长五分之一提前（5% 闸门仍在），长集仍是 15 秒。
    final prepareAt = duration > 0 && duration ~/ 5 < 15000
        ? duration ~/ 5
        : 15000;
    if (_standby != null) {
      if (_standbyOpen &&
          DateTime.now().difference(_standbyAt) > const Duration(minutes: 8)) {
        _dropStandby();
      }
      // 参考 FongMi：播满 15 秒就准备下一集（只预一集），不挤在片尾
      // 45 秒内突发解析+预取与当前播放抢带宽/解码。
      if (_standbyIndex >= 0) return;
      if (duration <= 0 ||
          position < prepareAt ||
          (local ? !localReady : ahead < 3000)) {
        // 缓冲领先掉到 3 秒内/拖回触发点前：不再新排预载。
        // 但已在解析/预取的不能取消——缓冲领先在 3 秒线上下抖动时
        // 反复取消重排，下一集永远备不好，看几集就加载一次。
        _pausePreloadUnlessLoading();
        return;
      }
    } else if (_queuePlayer != null) {
      if (DateTime.now().isBefore(_queueRetryAt)) {
        _tracePreload('queue_retry_wait');
        return;
      }
      if (_sleepAtEpisodeEnd || !_autoAdvance) {
        _dropQueuedNext();
        return;
      }
      if (_queuedIndex >= 0 &&
          DateTime.now().difference(_queuedAt) > const Duration(minutes: 8)) {
        _dropQueuedNext();
      }
      final canPrepare = player.platform is IOSMpvQueuePlayer
          ? state.playing && !state.buffering && _playIntent && position >= 2000
          : local
          ? localReady
          : ahead >= 3000;
      if (_queuedIndex >= 0) {
        _tracePreload('queued');
        return;
      }
      if (duration <= 0 || position < prepareAt || !canPrepare) {
        _tracePreload('wait');
        // 同 standby 分支：闸门掉下来只挡新排队，不取消在途预载。
        _pausePreloadUnlessLoading();
        return;
      }
    } else {
      if (!state.playing || state.buffering || !_playIntent) {
        _preloader.pause();
        return;
      }
      // 无 standby/queue 时计划只躺槽位（2 分钟过期），太早解析会
      // 过期后反复重解析；留到片尾 90 秒内再排。
      if (duration <= 0 ||
          position < 2000 ||
          duration - position > 90000 ||
          (!local && ahead < 5000)) {
        _preloader.pause();
        return;
      }
    }
    _tracePreload('schedule');
    _schedulePreload();
  }

  void _schedulePreload() {
    // 参考 FongMi：只预载下一集。旧深度 5 与槽位 2 分钟 TTL 矛盾，
    // 深层计划过期前用不上，却在片尾串行解析+预取 5 集（每集最高
    // 4MB）抢带宽，并把 Go 流会话推向 8 个上限触发淘汰，看几集卡一下。
    const depth = 1;
    final targets =
        <({Drama drama, Episode episode, int quality, bool online})>[];
    for (var step = 1; step <= depth; step++) {
      final index = _index + step;
      if (index < detail.episodes.length) {
        targets.add((
          drama: detail.drama,
          episode: detail.episodes[index],
          quality: _quality,
          online: _online,
        ));
      }
    }
    final season = detail.nextSeason;
    final remaining = detail.episodes.length - _index - 1;
    if (season != null && remaining <= 2) {
      unawaited(_warmNextSeason(season));
      final cached = _nextSeasonDetail;
      if (cached != null &&
          cached.drama.id == season.drama.id &&
          cached.episodes.isNotEmpty) {
        targets.add((
          drama: cached.drama,
          episode: cached.episodes.first,
          quality: _quality,
          online: _online,
        ));
      }
    }
    if (targets.isEmpty) {
      _preloader.pause();
      return;
    }
    _preloader.prepareMany(targets);
  }

  /// 提前把下一季的分集表拉回来，本季播完时直接接上，不再等一次网络往返。
  Future<void> _warmNextSeason(DramaSeason season) async {
    if (_closed ||
        _nextSeasonLoading ||
        _nextSeasonDetail?.drama.id == season.drama.id) {
      return;
    }
    _nextSeasonLoading = true;
    try {
      final next = await repository.detail(season.drama);
      if (_closed || detail.nextSeason?.drama.id != season.drama.id) return;
      if (next.episodes.isEmpty) return;
      _nextSeasonDetail = DramaDetail(
        repository.catalogUpdates.current(season.drama).merge(next.drama),
        next.episodes,
        warning: next.warning,
        seasons: detail.seasons,
        playLines: next.playLines,
        lineId: next.lineId,
      );
      _diary('[Play] ${season.label}已提前准备好，共 ${next.episodes.length} 集');
      _notify();
    } catch (error) {
      _diary('[Play] 提前准备${season.label}失败：${_diagnostic(error)}');
    } finally {
      _nextSeasonLoading = false;
    }
  }

  void _tracePreload(String decision) {
    if (player.platform is! IOSMpvQueuePlayer) return;
    final key = '$_generation:$_index:$decision';
    if (_preloadDecision == key) return;
    _preloadDecision = key;
    final state = player.state;
    unawaited(
      _recordVideoDiagnostic(
        'preload $decision index=$_index position_ms=${state.position.inMilliseconds} '
        'duration_ms=${state.duration.inMilliseconds} buffer_ms=${state.buffer.inMilliseconds} '
        'ahead_ms=${(state.buffer - state.position).inMilliseconds} '
        'playing=${state.playing} buffering=${state.buffering} foreground=$_foreground '
        'engaged=$_engaged local=${_plan?.local}',
      ).catchError((Object _) {}),
    );
  }

  void _playerError(String error) {
    if (_closed || !_acceptErrors || error.trim().isEmpty) return;
    final target = _diagnosticAddress.firstMatch(error)?.group(0);
    final plan = _plan;
    final planned = plan?.local == true
        ? 'local_file'
        : _diagnosticPlaybackTarget(plan?.url);
    _diary(
      '[Play] 播放器报错：${_diagnostic(error)} '
      'error_target=${_diagnosticPlaybackTarget(target)} plan_target=$planned',
    );
    if (_canFallbackEngine) {
      unawaited(_fallbackEngine('player_error'));
      return;
    }
    _queueRecovery('player_error');
  }

  void _resetSkip() {
    _skipIntroDone = false;
    _skipOutroDone = false;
  }

  /// 片头/片尾跳过：每集各触发一次，判定见 evaluateSkip。
  void _checkSkip() {
    if (_closed ||
        _loading ||
        _error != null ||
        !_foreground ||
        !_playIntent ||
        _openedIndex != _index ||
        !player.state.playing ||
        player.state.completed) {
      return;
    }
    final rule = skipRule;
    final position = player.state.position.inMilliseconds / 1000;
    final duration = player.state.duration.inMilliseconds / 1000;
    // 续播点本身已在片尾区间（上次停播存的就是这个位置）：
    // 预置 outroDone 让它自然播完走 _completed，否则一续播就
    // 立刻停播、存回同一位置，反复进出永远播不完也存不了
    // finished。只在打开后首次拿到时长时判定，手动拖进片尾
    // 区间仍正常触发跳过。
    if (_outroResumeCheckPending && duration > 0) {
      _outroResumeCheckPending = false;
      if (rule.outroSeconds > 0 &&
          duration > rule.outroSeconds &&
          _openedAt > 0 &&
          duration - _openedAt <= rule.outroSeconds) {
        _skipOutroDone = true;
      }
    }
    if (rule.isEmpty) return;
    // 自然播过/续播越过片头后，手动拖回片头内也不再重复跳。
    if (rule.introSeconds > 0 && position >= rule.introSeconds) {
      _skipIntroDone = true;
    }
    switch (evaluateSkip(
      positionSeconds: position,
      durationSeconds: duration,
      rule: rule,
      introDone: _skipIntroDone,
      outroDone: _skipOutroDone,
      audio: audio,
      hasNext: hasNext || detail.nextSeason != null,
    )) {
      case SkipAction.none:
        return;
      case SkipAction.seekIntro:
        _skipIntroDone = true;
        _diary('[Play] 跳过片头 ${rule.introSeconds}s');
        unawaited(seekTo(Duration(seconds: rule.introSeconds)));
      case SkipAction.advanceOutro:
        _skipOutroDone = true;
        _diary('[Play] 跳过片尾 ${rule.outroSeconds}s，下一集');
        if (_sleepAtEpisodeEnd || !_autoAdvance) {
          if (_sleepAtEpisodeEnd) _clearSleep();
          _stop();
          _notify();
          if (preview) onPreviewEnded?.call();
        } else if (hasNext) {
          unawaited(play(_index + 1));
        } else {
          unawaited(_playNextSeason());
        }
      case SkipAction.stopOutro:
        _skipOutroDone = true;
        _diary('[Play] 跳过片尾 ${rule.outroSeconds}s，本剧结束');
        if (_sleepAtEpisodeEnd) _clearSleep();
        _stop();
        _notify();
        if (preview) onPreviewEnded?.call();
    }
  }

  void _completed(bool completed) {
    if (!completed || _loading || _closed || !_acceptErrors || _error != null) {
      return;
    }
    final platform = player.platform;
    if (platform is IOSMpvQueuePlayer && platform.hasQueuedNext) return;
    final duration = player.state.duration;
    final position = player.state.position;
    // 暂停中拖到片尾触发 completed 不能擅自连播/恢复：
    // 播放意图为假时只走停播分支（与 _checkSkip 同口径）。
    final autoAdvance = _autoAdvance && _playIntent;
    if (_playIntent &&
        (duration <= Duration.zero
            ? position <= Duration.zero
            : position < duration - const Duration(seconds: 2))) {
      _queueRecovery('early_completion');
    } else if (_foreground && autoAdvance && hasNext && !_sleepAtEpisodeEnd) {
      unawaited(play(_index + 1));
    } else if (_foreground &&
        autoAdvance &&
        !_sleepAtEpisodeEnd &&
        detail.nextSeason != null) {
      unawaited(_playNextSeason());
    } else {
      if (_sleepAtEpisodeEnd) _clearSleep();
      _stop();
      _notify();
      if (preview) onPreviewEnded?.call();
    }
  }

  void _stop() {
    _playIntent = false;
    _syncHealthTimer();
    endBoost();
    unawaited(player.pause());
    unawaited(saveProgress());
    // 停播（片尾/播完/睡眠/暂停）后 standby 不再无限期占着
    // 播放器与下一集计划：统一走 idle 释放，1 分钟内恢复播放
    // 则由 _setPlaying 取消。
    _scheduleStandbyIdle();
  }

  void syncSeasons(List<DramaSeason> seasons) {
    if (_closed ||
        seasons.isEmpty ||
        identical(seasons, detail.seasons) ||
        !seasons.any((season) => season.drama.id == detail.drama.id)) {
      return;
    }
    _nextSeasonDetail = null;
    _nextSeasonLoading = false;
    detail = DramaDetail(
      detail.drama,
      detail.episodes,
      warning: detail.warning,
      seasons: seasons,
      playLines: detail.playLines,
      lineId: detail.lineId,
    );
    // 季表是异步到的：不通知的话，directPlay 跳过详情页后
    // 播放页的相关季条/选集面板全季入口要等下一次无关通知
    // 才出现，暂停或加载中可能一直没有。
    _notify();
  }

  /// 切换播放线路：保持当前集号与进度，地址随新线路重新解析。
  void switchLine(String lineId, {bool auto = false}) {
    if (!_usable || lineId == detail.lineId) return;
    final line = detail.playLines
        .where((item) => item.id == lineId)
        .firstOrNull;
    if (line == null || line.episodes.isEmpty) return;
    if (!auto) {
      // 手动换线重新计数；自动换线保留已试记录防来回跳。
      _triedLines.clear();
      _triedSources.clear();
    }
    _triedLines.add(lineId);
    final number = detail.episodes[_index].number;
    final position = currentPosition;
    var index = line.episodes.indexWhere((episode) => episode.number == number);
    if (index < 0) index = _index.clamp(0, line.episodes.length - 1);
    // 先按旧线路集号存进度再换表：play() 内的 saveProgress
    // 此时 detail 已是新线路、_openedIndex 还是旧下标，
    // 线路集号错位时会把进度存到错误集上。
    unawaited(saveProgress());
    detail = DramaDetail(
      detail.drama,
      line.episodes,
      warning: detail.warning,
      seasons: detail.seasons,
      playLines: detail.playLines,
      lineId: line.id,
    );
    _openedIndex = -1;
    _dropStandby();
    // 队列里排的是旧线路的下一集，不丢会串到旧线路续播，
    // 且下标错位时还可能被 play() 当成本集 commit。
    _dropQueuedNext();
    _preloader.clear();
    unawaited(
      store.setPlayLine(detail.drama.id, line.id).catchError((_) => false),
    );
    _notify();
    // 暂停中换线只换地址不擅自开播（自动换线同理）。
    unawaited(
      play(
        index,
        position: position,
        playWhenReady: _playIntent,
        autoSwitch: auto,
      ),
    );
  }

  bool get switchingSeason => _advancingSeason;

  Future<void> _playNextSeason() async {
    final season = detail.nextSeason;
    if (season == null) return;
    _diary('[Play] 本季播完，切换到${season.label}');
    await _switchSeason(
      season,
      resume: false,
      preloaded: _nextSeasonDetail?.drama.id == season.drama.id
          ? _nextSeasonDetail
          : null,
    );
  }

  Future<bool> playSeason(DramaSeason season) async {
    if (season.drama.id == detail.drama.id) return true;
    _diary('[Play] 手动切换到${season.label}');
    return _switchSeason(season, resume: true);
  }

  Future<bool> _switchSeason(
    DramaSeason season, {
    required bool resume,
    DramaDetail? preloaded,
  }) async {
    if (_advancingSeason || !_usable) return false;
    _advancingSeason = true;
    final ticket = _generation;
    // 换季若已把下一季首集开进 standby 播放器，就别丢掉它。
    final keepStandby =
        _standbyOpen &&
        _standbyIndex == 0 &&
        _standbySeasonId == season.drama.id;
    if (!keepStandby) _dropStandby();
    // 队列里排的是旧季的下一集，换季等待期间也不能让它串播。
    _dropQueuedNext();
    if (preloaded == null) _preloader.clear();
    _notify();
    try {
      await saveProgress();
      final next = preloaded ?? await repository.detail(season.drama);
      if (!_current(ticket) || !_foreground) return false;
      if (next.episodes.isEmpty) {
        throw AppFailure(tr('{0}暂时没有可播放的分集', [season.label]));
      }
      final watch = resume ? store.watched(season.drama.id) : null;
      final index = resumeEpisodeIndex(next.episodes, watch);
      final position =
          watch != null &&
              !watch.finished &&
              watch.episode == next.episodes[index].number
          ? watch.position
          : 0.0;
      final remembered = store.playLineOf(season.drama.id);
      final line =
          next.playLines.where((item) => item.id == remembered).firstOrNull ??
          next.playLines.firstOrNull;
      detail = DramaDetail(
        repository.catalogUpdates.current(season.drama).merge(next.drama),
        line?.episodes ?? next.episodes,
        warning: next.warning,
        seasons: detail.seasons,
        playLines: next.playLines,
        lineId: line?.id ?? '',
      );
      _nextSeasonDetail = null;
      _openedIndex = -1;
      _index = index;
      _online = false;
      _resetSkip();
      _notify();
      // 手动换季尊重暂停；自动接下一季时 _playIntent 本就为真。
      await play(index, position: position, playWhenReady: _playIntent);
      return true;
    } catch (error) {
      _diary('[Play] 切换${season.label}失败：${_diagnostic(error)}');
      if (_current(ticket)) _stop();
      _notify();
      return false;
    } finally {
      _advancingSeason = false;
    }
  }

  void _clearSleep() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepAt = null;
    _sleepMinutes = 0;
    _sleepAtEpisodeEnd = false;
  }

  void setSleepTimer({int minutes = 0, bool episodeEnd = false}) {
    if (_closed) return;
    _clearSleep();
    if (episodeEnd) {
      _sleepAtEpisodeEnd = true;
      _dropQueuedNext();
    } else if (minutes > 0) {
      final after = Duration(minutes: minutes);
      _sleepMinutes = minutes;
      _sleepAt = DateTime.now().add(after);
      _sleepTimer = Timer(after, () {
        _clearSleep();
        if (!_closed) _stop();
        _notify();
      });
    }
    _notify();
  }

  void _queueRecovery(String reason) {
    if (_closed || !_acceptErrors || _error != null) return;
    _pendingError = true;
    if (!_foreground || (_errorTimer?.isActive ?? false)) return;
    final ticket = _generation;
    final position = player.state.position;
    _errorTimer = Timer(const Duration(milliseconds: 900), () {
      if (!_foreground) return;
      if (!_current(ticket) || !_acceptErrors) {
        // 已切集/已进入恢复：这个 pending 不能留着，
        // 否则下次切前台会对新集误触发一次恢复。
        _pendingError = false;
        return;
      }
      _pendingError = false;
      final state = player.state;
      if (state.playing &&
          !state.buffering &&
          (state.width ?? 0) > 0 &&
          state.position > position + const Duration(milliseconds: 300)) {
        return;
      }
      unawaited(_recover(reason));
    });
  }

  Future<void> _recover(String reason) async {
    final current = _plan;
    if (_closed ||
        !_acceptErrors ||
        !_foreground ||
        current == null ||
        _error != null) {
      return;
    }
    _acceptErrors = false;
    _syncHealthTimer();
    danmaku.setPlan(null);
    _errorTimer?.cancel();
    _pendingError = false;
    if (_canFallbackEngine) {
      await _fallbackEngine(reason);
      return;
    }
    final position = currentPosition;
    final action = current.local
        ? PlaybackRecoveryAction.stop
        : _recovery.next(current, allowAlternative: _failureMode.triesLine);
    _diary(
      '[Play] 自动恢复 原因=$reason 处理=${action.name} 线路=${current.routeIndex + 1}/${current.routeCount}',
    );
    if (action != PlaybackRecoveryAction.stop) {
      await play(_index, position: position, recovery: action);
      return;
    }
    // 按设置处理：自动=先换线后换站，只换线/只换站各走一路，
    // 关闭则直接停下来报错。同集同进度续播，已试记录防死循环。
    if (!current.local && _failureMode.triesLine) {
      _triedLines.add(detail.lineId);
      final nextLine = nextUntriedLineId(
        detail.playLines,
        detail.lineId,
        _triedLines,
      );
      if (nextLine != null) {
        _diary('[Play] 自动换线 ${detail.lineId} -> $nextLine');
        _acceptErrors = true;
        switchLine(nextLine, auto: true);
        return;
      }
    }
    if (!current.local && _failureMode.triesSource) {
      final ticket = _generation;
      if (await _switchSourceAuto(position, ticket)) return;
      if (!_current(ticket)) return;
    }
    _resumePosition = position;
    final ticket = _generation;
    try {
      await _serialize(() async {
        if (!_current(ticket)) return;
        try {
          await saveProgress();
          _openedIndex = -1;
          await player.stop();
        } finally {
          await _release(current.session);
        }
      });
    } catch (_) {}
    if (!_current(ticket)) return;
    _loading = false;
    _localFailure = current.local;
    _loginRequired = false;
    _verifyRequired = false;
    final symptom = switch (reason) {
      'position_stalled_20s' => tr('画面长时间没有进度'),
      'early_completion' => tr('视频提前结束'),
      'open_exception' => tr('视频打开失败'),
      _ => tr('播放器报错'),
    };
    _error = directPlayback
        ? tr('{0}，这个文件或网址没能播放。可重试，或换一个文件/网址。', [symptom])
        : current.local
        ? tr('{0}，本地视频没能播放。可重试或重新下载，也可以改为在线播放。', [symptom])
        : _failureMode == PlaybackFailureMode.off
        ? tr('{0}，自动换线/换站已关闭。可重试、手动换线或换源。', [symptom])
        : _triedSources.length > 1
        ? tr('{0}，全部线路和站源都试过了。可重试或换一集。', [symptom])
        : detail.playLines.length > 1
        ? tr('{0}，全部线路都试过了。可重试、换源或换一集。', [symptom])
        : tr('{0}，自动恢复未成功。可重试、换一集或选择其他清晰度。', [symptom]);
    // 报错停下后 standby 同样走 idle 释放（见 _scheduleStandbyIdle
    // 对 _error 的判定）；1 分钟内重试成功则保留。
    _scheduleStandbyIdle();
    _notify();
  }

  /// 解析播放地址阶段就失败（爬虫详情/播放解析报错等）时按设置
  /// 自动换线/换站；本地文件、需登录、直连不换。
  Future<bool> _autoSwitchAfterLoadFailure(
    Object error,
    double position,
    int ticket,
  ) async {
    final mode = _failureMode;
    if (mode == PlaybackFailureMode.off ||
        !_foreground ||
        directPlayback ||
        (error is AppFailure &&
            (error.code == 'local_media' || error.code == 'source_login'))) {
      return false;
    }
    if (mode.triesLine) {
      _triedLines.add(detail.lineId);
      final nextLine = nextUntriedLineId(
        detail.playLines,
        detail.lineId,
        _triedLines,
      );
      if (nextLine != null) {
        _diary('[Play] 解析失败自动换线 ${detail.lineId} -> $nextLine');
        switchLine(nextLine, auto: true);
        return true;
      }
    }
    if (mode.triesSource) return _switchSourceAuto(position, ticket);
    return false;
  }

  /// 自动换站：其他站点聚搜精确同名剧，挑未试过的站点取详情，
  /// 同集号同进度续播；候选详情失败/无同集就试下一候选，
  /// 最多试 5 个站点。全部不行返回 false 交上层报错。
  Future<bool> _switchSourceAuto(double position, int ticket) async {
    if (_switchingSource || !_foreground || directPlayback) {
      return false;
    }
    _switchingSource = true;
    final owner = Object();
    _switchSourceOwner = owner;
    _loading = true;
    _loadingMessage = tr('正在自动换站');
    _error = null;
    _clearFallbackMark();
    _acceptErrors = false;
    _notify();
    try {
      _triedSources.add(detail.drama.source);
      final title = detail.drama.title;
      final number = detail.episodes[_index].number;
      final candidates = await _sourceCandidates(title);
      if (!_current(ticket) || !_foreground) return false;
      for (final candidate in candidates.take(5)) {
        _triedSources.add(candidate.source);
        final DramaDetail next;
        try {
          next = await repository
              .detail(candidate)
              .timeout(const Duration(seconds: 20));
        } catch (_) {
          continue;
        }
        if (!_current(ticket) || !_foreground) return false;
        // 候选搜索/详情耗时较长，期间用户在设置里改成只换线/关闭
        // 就不再换站，不能等切过去才发现开关没生效。
        if (!_failureMode.triesSource) return false;
        final remembered = store.playLineOf(candidate.id);
        final line =
            next.playLines.where((item) => item.id == remembered).firstOrNull ??
            next.playLines.firstOrNull;
        final episodes = line?.episodes ?? next.episodes;
        final index = episodes.indexWhere(
          (episode) => episode.number == number,
        );
        if (index < 0) continue;
        await saveProgress();
        if (!_current(ticket) || !_foreground) return false;
        _diary('[Play] 自动换站 ${detail.drama.source} -> ${candidate.source}');
        detail = DramaDetail(
          repository.catalogUpdates.current(candidate).merge(next.drama),
          episodes,
          warning: next.warning,
          seasons: next.seasons,
          playLines: next.playLines,
          lineId: line?.id ?? '',
        );
        _nextSeasonDetail = null;
        _nextSeasonLoading = false;
        _openedIndex = -1;
        _online = false;
        _triedLines.clear();
        if (detail.lineId.isNotEmpty) _triedLines.add(detail.lineId);
        _dropStandby();
        // 队列里排的是旧站点的下一集，换站后不能串播。
        _dropQueuedNext();
        _preloader.clear();
        _resetSkip();
        _notify();
        // 先释放换站守卫再 play：新站解析失败时 play 内部会
        // 再走自动换线/换站，守卫还占着会让换站直接返回
        // false、停在报错，剩下的候选站永远试不到。
        // 已试站点记录防来回跳。
        if (identical(_switchSourceOwner, owner)) {
          _switchSourceOwner = null;
          _switchingSource = false;
        }
        // 暂停中自动换站只换地址不擅自开播。
        await play(
          index,
          position: position,
          playWhenReady: _playIntent,
          autoSwitch: true,
        );
        return true;
      }
      return false;
    } finally {
      if (identical(_switchSourceOwner, owner)) {
        _switchSourceOwner = null;
        _switchingSource = false;
      }
    }
  }

  /// 聚搜候选：站点可能上百个，不等全部搜完——凑够 3 个未试
  /// 候选、已搜 40 站或 15 秒到点就先用手里的。
  Future<List<Drama>> _sourceCandidates(String title) async {
    final aggregate = AggregateSearch(repository, store);
    var latest = const <Drama>[];
    final done = Completer<List<Drama>>();
    void finish() {
      if (!done.isCompleted) done.complete(latest);
    }

    final timer = Timer(const Duration(seconds: 15), finish);
    final subscription = aggregate
        .search(title, excludeSource: detail.drama.source, exactTitle: title)
        .listen(
          (progress) {
            final variants =
                progress.groups.firstOrNull?.variants ?? const <Drama>[];
            latest = untriedSourceCandidates(variants, _triedSources);
            if (latest.length >= 3 ||
                progress.done >= 40 ||
                progress.finished) {
              finish();
            }
          },
          onError: (_) => finish(),
          onDone: finish,
        );
    try {
      return await done.future;
    } finally {
      timer.cancel();
      await subscription.cancel();
    }
  }

  Future<void> _release(String session) async {
    if (session.isEmpty) return;
    await repository.release(session).catchError((Object _) {});
  }

  Future<void> _serialize(Future<void> Function() operation) {
    final next = _operations.catchError((Object _) {}).then((_) => operation());
    _operations = next;
    return next;
  }

  Future<void> _configure(Player target, PlaybackPlan plan) async {
    final platform = target.platform;
    if (platform is! NativePlayer) return;
    // 代理链路：代理开启且本地端口在监听时，mpv 取流也走本地代理，墙外源
    // 经内核出站；代理关闭/未监听则清空代理直连，不留死代理把源站堵死。
    try {
      final proxy = await repository.proxyAgentStatus();
      final proxyOn = proxy.enabled && proxy.running && proxy.port > 0;
      await platform.setProperty(
        'http-proxy',
        proxyOn ? 'http://127.0.0.1:${proxy.port}' : '',
      );
    } catch (_) {}
    await _refreshProxyDiag();
    final decoder = store.playbackPreferences.televisionDecoder;
    final hwdec = switch (decoder) {
      TelevisionDecoder.software => 'no',
      TelevisionDecoder.hardwareDirect when Platform.isAndroid => 'mediacodec',
      TelevisionDecoder.hardware when Platform.isAndroid => 'mediacodec-copy',
      TelevisionDecoder.hardware when Platform.isIOS || Platform.isMacOS =>
        'videotoolbox-copy',
      TelevisionDecoder.hardware when Platform.isLinux => 'auto-copy',
      TelevisionDecoder.optimized || TelevisionDecoder.hardwareDirect
          when Platform.isIOS =>
        'videotoolbox,videotoolbox-copy',
      _ when Platform.isIOS => 'videotoolbox-copy',
      _ when Platform.isWindows => 'd3d11va',
      _ when Platform.isAndroid => 'auto-safe',
      _ when Platform.isMacOS => 'auto-safe',
      _ when Platform.isLinux => 'auto-safe',
      _ => null,
    };
    if (hwdec != null) {
      await platform.setProperty('hwdec', hwdec);
      if (Platform.isIOS) {
        String configured;
        try {
          configured = await platform.getProperty('hwdec');
          if (configured.isEmpty) configured = 'unavailable';
        } catch (error) {
          configured = tr('读取失败({0})', [error.runtimeType]);
        }
        final role = identical(target, _player) ? 'active' : 'standby';
        unawaited(
          _recordVideoDiagnostic(
            'configure player=$role session=${plan.session} '
            'decoder=${decoder.name} hwdec_requested=$hwdec '
            'hwdec_option=$configured',
          ),
        );
      }
    }
    if (Platform.isAndroid) {
      await platform.setProperty('hwdec-codecs', 'all');
      await platform.setProperty('vd-lavc-skiploopfilter', 'nonkey');
      await platform.setProperty('vd-lavc-threads', '4');
      await platform.setProperty('vd-lavc-fast', 'yes');
      await platform.setProperty('video-sync', 'audio');
      await platform.setProperty('framedrop', 'vo');
    }
    // 直播流（秀场/主播站的 flv）没有总时长，不能按点播的大缓存策略配：
    // 预读窗口 30 秒会把带宽吃到零余量，任何抖动都表现为一顿一顿；
    // 断流后 reconnect 还要重新缓存一遍不存在的 30 秒。这里单独走低延迟配法。
    final liveUrl = plan.decryptedOrRawUrl.toLowerCase();
    // 回环代理地址(127.0.0.1)不含 .flv//live/ 关键词，直播标志由 Go 按后端原始
    // 流地址判好随 plan.live 带回；URL 关键词仅作非 Go 链路的兜底。
    final liveStream = !plan.local &&
        (plan.live ||
            liveUrl.contains('.flv') ||
            liveUrl.contains('wssecret') ||
            liveUrl.contains('/live/'));
    await platform.setProperty(
      'demuxer-lavf-o',
      [
        'seg_max_retry=3',
        'strict=experimental',
        'allowed_extensions=ALL',
        if (!plan.local) ...[
          // 网络流断流自动重连，直播掉线不用手动点
          'reconnect=1',
          'reconnect_streamed=1',
          // 点播断流后最多等 3s 就重试（原 5s 干等，弱网下容易一直卡在 0 缓冲）
          liveStream ? 'reconnect_delay_max=2' : 'reconnect_delay_max=3',
        ],
        if (liveStream) ...[
          // 直播不探测尾部、不扫全流：探太深就起播慢，抖一下还要重来
          'analyzeduration=1500000',
          'probesize=500000',
          'fflags=nobuffer',
        ],
        plan.local
            ? 'protocol_whitelist=[file,crypto,data]'
            : 'protocol_whitelist=[http,https,tcp,tls,crypto,data,file]',
        if (plan.decryptionKey.isNotEmpty)
          'decryption_key=${plan.decryptionKey}',
      ].join(','),
    );
    // 点播弱网首帧偏慢：超时从 20s 放宽到 30s，避免第一分片还没到就被误判失败；
    // 直播维持 8s 保低延迟。
    await platform.setProperty('network-timeout', liveStream ? '8' : '30');
    // 回环喂流（127.0.0.1）不暴露可 seek 元信息，mpv 拖进度会报
    // "Cannot seek in this stream"；强制按可 seek 处理，避免拖动直接报错。
    try {
      await platform.setProperty('force-seekable', 'yes');
    } catch (_) {}
    // 有些源站的 m3u8 分片必须带 Referer 才给下一片，
    // 少这一个头就是“能播一两秒、拖一下就又有一两秒”那种怪现象。
    if (!plan.local) {
      final mediaUri = Uri.tryParse(plan.decryptedOrRawUrl);
      final host = mediaUri?.host ?? '';
      if (host.isNotEmpty) {
        final origin = '${mediaUri!.scheme}://$host';
        try {
          await platform.setProperty(
            'http-header-fields',
            'Referer: $origin/,Origin: $origin',
          );
        } catch (_) {}
      }
    }
    // 满速预读：mpv 默认只缓存 10 秒、ffmpeg 每次只读 32KiB，
    // 网络流因此长期停在几十~几百 KB/s。这里把预读窗口和读取块一次拉到最大，
    // 让它开播就把带宽吃满。逐条 try：个别属性在某些平台不存在时不能拖垮整段配置。
    // 直播流反过来：缓存压到几秒、余量留足，卡顿时才能立刻回弹追上直播点。
    final bufferMode = store.playbackPreferences.bufferMode;
    final cacheProfile = liveStream
        ? const {
            'cache': 'yes',
            'cache-pause': 'no',
            'cache-pause-initial': 'no',
            'cache-pause-wait': '1',
            'cache-secs': '4',
            'cache-on-disk': 'no',
            'demuxer-max-bytes': '25165824',
            'demuxer-max-back-bytes': '2097152',
            'demuxer-readahead-secs': '2',
            'demuxer-thread': 'yes',
            'demuxer-lavf-buffersize': '524288',
            'stream-buffer-size': '2097152',
          }
        : switch (bufferMode) {
            // 大缓冲：预读三分钟、内存上限 512MiB。源站抖一下、换段慢一点
            // 都靠缓存顶过去，是弱网最稳的一档；代价是首帧与拖动响应略慢。
            BufferMode.large => const {
              'cache': 'yes',
              'cache-pause': 'no',
              'cache-pause-initial': 'no',
              'cache-secs': '180',
              'cache-on-disk': 'no',
              'demuxer-max-bytes': '512MiB',
              'demuxer-max-back-bytes': '256MiB',
              'demuxer-readahead-secs': '180',
              'demuxer-thread': 'yes',
              'demuxer-lavf-buffersize': '4194304',
              'stream-buffer-size': '50331648',
              'demuxer-seekable-cache': 'yes',
              'http-reconnect': 'yes',
              'network-timeout': '30',
            },
            // 低延迟：能播就行，拖动/换集后立刻响应，代价是抗抖动差。
            BufferMode.lowLatency => const {
              'cache': 'yes',
              'cache-pause': 'no',
              'cache-pause-initial': 'no',
              'cache-pause-wait': '1',
              'cache-secs': '3',
              'cache-on-disk': 'no',
              'demuxer-max-bytes': '16777216',
              'demuxer-max-back-bytes': '4194304',
              'demuxer-readahead-secs': '1',
              'demuxer-thread': 'yes',
              'demuxer-lavf-buffersize': '262144',
              'stream-buffer-size': '1048576',
              'demuxer-seekable-cache': 'yes',
              'http-reconnect': 'yes',
            },
            BufferMode.balanced => const {
              'cache': 'yes',
              'cache-pause': 'no',
              'cache-secs': '30',
              'cache-on-disk': 'no',
              'demuxer-max-bytes': '256MiB',
              'demuxer-max-back-bytes': '64MiB',
              'demuxer-readahead-secs': '30',
              'demuxer-thread': 'yes',
              // ffmpeg 单次读取块，默认 32KiB 是拉不快的元凶之一；弱网下
              // 读到 4MB 一批，减少分片反复握手次数
              'demuxer-lavf-buffersize': '4194304',
              // 流缓冲 24MB，弱网/抖动时靠已缓存分片顶过去
              'stream-buffer-size': '25165824',
              // seek 后不要丢掉已缓冲的分片；断流由 http 层自己重连
              'demuxer-seekable-cache': 'yes',
              'http-reconnect': 'yes',
            },
          };
    for (final entry in cacheProfile.entries) {
      try {
        await platform.setProperty(entry.key, entry.value);
      } catch (_) {}
    }
    // 把实际生效的缓冲档位与关键缓存参数落诊断，便于真机对照确认大缓冲档
    // 确实生效（cache-secs / 内存上限 / 预读窗口 / 流缓冲 / 超时）。
    unawaited(
      _recordVideoDiagnostic(
        'configure cache=${liveStream ? 'live' : bufferMode.name} '
        'cache-secs=${cacheProfile['cache-secs']} '
        'demuxer-max-bytes=${cacheProfile['demuxer-max-bytes']} '
        'demuxer-readahead-secs=${cacheProfile['demuxer-readahead-secs']} '
        'stream-buffer-size=${cacheProfile['stream-buffer-size']} '
        'network-timeout=${cacheProfile['network-timeout'] ?? (liveStream ? '8' : '30')}',
      ),
    );
    if (Platform.isLinux) {
      await platform.setProperty('audio-stream-silence', 'yes');
    }
    // 无条件按 _videoHidden 写 vid：只在 iOS/听剧时写的话，
    // 非 iOS 听剧期间新开的集 vid=no，关听剧后没人写回 auto，
    // 永久黑屏只剩声音。
    await platform.setProperty('vid', _videoHidden ? 'no' : 'auto');

    // iOS mpv 增强调优：NV12 零拷贝、直渲染、ASS 排版、HDR 映射、人声预设等。
    // 仅作用于 NativePlayer(libmpv)；AVPlayer/Exo 内核不接 mpv 属性。
    if (Platform.isIOS && platform is NativePlayer) {
      await IosMpvProfile.applyToPlayer(
        platform.setProperty,
        hdr: IosHdrToneMappingMode.fromId(null),
        vocal: VocalLoudnessPreset.fromId(null),
        isLive: liveStream,
      );
    }
  }

  Future<void> play(
    int index, {
    double position = 0,
    PlaybackRecoveryAction? recovery,
    bool playWhenReady = true,
    bool autoSwitch = false,
  }) async {
    if (!_usable || index < 0 || index >= detail.episodes.length) return;
    _queueRetryAt = DateTime(2000);
    endBoost();
    _staleAudio = false;
    _cancelResumeWatchdog();
    if (index != _index) {
      _online = false;
      // 自动换线/换站时集号不变但下标可能变，已试记录不能清，
      // 否则会在失败线路/站点间来回跳。
      if (!autoSwitch) {
        _triedLines.clear();
        _triedSources.clear();
      }
    }
    if (recovery == null &&
        position == 0 &&
        _standbyIsCurrentSeason &&
        _standbyIndex == index &&
        !_online) {
      return _swap(index, playWhenReady);
    }
    if (recovery == null &&
        position == 0 &&
        _queuedPlan != null &&
        _queuedIndex == index &&
        !_online) {
      final queue = _queuePlayer;
      if (queue != null) {
        final entryGeneration = _generation;
        final queuedTag = _queuedTag;
        final advanced = await queue
            .advanceNextItem(play: _foreground && playWhenReady)
            .catchError((Object _) => false);
        if (advanced) {
          // await 期间已有别的切集接管（队列已丢/已提交）时
          // 不能再 commit 一次，把新集状态覆盖回去。
          if (_generation == entryGeneration && _queuedTag == queuedTag) {
            _commitQueuedTransition(index: index, playWhenReady: playWhenReady);
          }
          return;
        }
        // 连点下一集：第一次已 commit 到本集，第二次 advance
        // 失败后不能落到下面把本集从头重开。
        if (_generation != entryGeneration && _index == index) return;
      }
    }
    _dropStandby();
    _dropQueuedNext();
    _clearReadyPlay();
    final warmed = recovery == null
        ? _preloader.take(
            detail.drama,
            detail.episodes[index],
            quality: _quality,
            online: _online,
          )
        : null;
    _preloader.pause();
    final ticket = ++_generation;
    _seekSequence++;
    _seekWatchdog?.cancel();
    danmaku.setPlan(null);
    _acceptErrors = false;
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    if (recovery == null) {
      _recovery.reset();
      _playIntent = playWhenReady;
      if (index != _index || position == 0) _resetSkip();
    }
    _resumePosition = position;
    _seekAllowDropUntil = null;
    _openedAt = position;
    // 起播诊断计时起点：本次点播放/换集/换线开始记。
    _playStartedAt = DateTime.now();
    _resolvedAt = null;
    _openReturnedAt = null;
    _firstFrameAt = null;
    _diagRouteLabel = '';
    _diagProxyNode = '';
    _diagTrafficLine = '';
    _lastProxyUp = _lastProxyDown = _lastDirectUp = _lastDirectDown = null;
    _lastTrafficAt = null;
    _outroResumeCheckPending = position > 0;
    _index = index;
    _audioDetected = false;
    _loading = true;
    _error = null;
    _clearFallbackMark();
    _localFailure = false;
    _loginRequired = false;
    _verifyRequired = false;
    _loadingMessage = switch (recovery) {
      PlaybackRecoveryAction.alternative => tr('正在切换备用线路'),
      PlaybackRecoveryAction.refresh => tr('正在重新获取播放地址'),
      _ => tr('正在准备播放'),
    };
    _notify();
    PlaybackPlan? prepared;
    PlaybackPlan? retained;
    var installed = false;
    try {
      await _serialize(() async {
        if (!_current(ticket)) return;
        unawaited(saveProgress());
        _openedIndex = -1;
        await player.stop();
        final previous = _plan;
        _plan = null;
        if (recovery == PlaybackRecoveryAction.alternative) {
          retained = previous;
        } else if (previous != null) {
          unawaited(_release(previous.session));
        }
      });
      if (!_current(ticket)) return;
      prepared = retained != null
          ? await _loader.fallback(retained!)
          : warmed != null
          ? await _loader.use(warmed)
          : await _loader.load(
              detail.drama,
              detail.episodes[index],
              quality: _quality,
              online: _online,
            );
      if (prepared == null) return;
      _resolvedAt = DateTime.now();
      final plan = prepared;
      await _serialize(() async {
        if (!_current(ticket)) {
          await _release(plan.session);
          return;
        }
        if (plan.url.isEmpty) throw AppFailure(tr('站源未返回播放地址，请重试'));
        // 系统 AVPlayer 原生不解 flv 直播容器：半糖这类直播不进 AvPlayer，
        // 直接回落 mpv 本机播放，避免卡在 readyToPlay 但无首帧。
        if (_player.platform is IOSAvPlayer && _isUnsupportedAvLive(plan)) {
          _plan = plan;
          await _fallbackEngine('unsupported_live_container');
          return;
        }
        await _configure(player, plan);
        await _limitCache(player, !_engaged);
        await _selectAudio(player, true);
        _plan = plan;
        installed = true;
        _acceptErrors = true;
        if (Platform.isIOS) {
          _openingVideoGeneration = ticket;
          _notify();
        }
        final startPlaying = _foreground && _playIntent;
        final waitForVideo = startPlaying &&
            Platform.isIOS &&
            !_listenOnly &&
            !_videoHidden &&
            player.platform is NativePlayer;
        unawaited(
          _recordVideoDiagnostic(
            'open 集=${index + 1}/${detail.episodes.length} '
            '线路=${plan.routeIndex + 1}/${plan.routeCount} '
            '本地=${plan.local} 解密=${plan.decryptedUrl.isNotEmpty} '
            '起播=${startPlaying} 等画面=${waitForVideo} '
            '位置=${(position * 1000).round()}ms '
            '地址=${_diagnosticPlaybackTarget(plan.url)} '
            '引擎=$activeEngineLabel',
          ),
        );
        await player.open(
          Media(
            _mediaUrl(player, plan),
            httpHeaders: plan.headers,
            start: position > 0
                ? Duration(milliseconds: (position * 1000).round())
                : null,
            extras: _mediaExtras(
              'ep:$index:${++_queueSequence}',
              detail.drama,
              detail.episodes[index],
              plan: plan,
            ),
          ),
          play: startPlaying && !waitForVideo,
        );
        _openReturnedAt = DateTime.now();
        if (!_current(ticket)) return;
        if (waitForVideo) _armReadyPlay(player, ticket);
        _openedIndex = index;
        _health.reset();
        await _applySubtitles(player, plan);
        await _setRate(_rate);
        if (!_current(ticket)) return;
        _loading = false;
        final keepPlaying = _foreground && _playIntent;
        if (!waitForVideo &&
            Platform.isIOS &&
            startPlaying != keepPlaying) {
          await (keepPlaying ? player.play() : player.pause());
          if (!_current(ticket)) return;
        }
        _notify();
        danmaku.setPlan(plan);
        _syncDanmaku();
      });
    } catch (error) {
      if (_current(ticket)) {
        _clearReadyPlay();
        if (prepared != null && identical(_plan, prepared)) {
          _acceptErrors = true;
          if (_canFallbackEngine) {
            await _fallbackEngine('open_exception');
          } else {
            _queueRecovery('open_exception');
          }
        } else {
          if (prepared != null) await _release(prepared.session);
          if (_current(ticket) &&
              await _autoSwitchAfterLoadFailure(error, position, ticket)) {
            return;
          }
          if (_current(ticket)) {
            _diary('[Play] 无法播放：${_diagnostic(error)}');
            _loading = false;
            _localFailure = error is AppFailure && error.code == 'local_media';
            _loginRequired =
                error is AppFailure && error.code == 'source_login';
            // 模块的报错文案里写着「请点去验证」「需要人机验证式的登录」时，
            // 只给一个「重试」按钮等于死路，必须把验证入口放出来。
            final message = error is AppFailure ? error.message : '';
            _verifyRequired = !_loginRequired && _needsBrowserVerify(message);
            if (_verifyRequired) {
              unawaited(ModuleAuthStore.noteVerifyNeeded(detail.drama.source));
            }
            _error = error is AppFailure
                ? error.message
                : tr('无法播放这一集，请重试或换一集。');
            _notify();
          }
        }
      } else if (prepared != null && !installed) {
        await _release(prepared.session);
      }
    } finally {
      if (_openingVideoGeneration == ticket) _openingVideoGeneration = null;
      if (warmed != null && !installed) await _release(warmed.session);
      if (retained != null) await _release(retained!.session);
    }
  }

  Future<void> _swap(int index, bool playWhenReady) async {
    final plan = _standbyPlan!;
    final next = _standby!;
    final previous = _player;
    final previousPlan = _plan;
    final volume = previous.state.volume;
    unawaited(saveProgress());
    _preloader.pause();
    final ticket = ++_generation;
    _seekSequence++;
    _seekWatchdog?.cancel();
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    _recovery.reset();
    _playIntent = playWhenReady;
    _resumePosition = 0;
    _seekAllowDropUntil = null;
    _openedAt = 0;
    _index = index;
    _audioDetected = false;
    _resetSkip();
    _error = null;
    _clearFallbackMark();
    _localFailure = false;
    _loginRequired = false;
    _verifyRequired = false;
    _loading = false;
    _standbyPlan = null;
    _standbyIndex = -1;
    _standbySeasonId = '';
    _standbyOpen = false;
    _player = next;
    _standby = previous;
    _plan = plan;
    _bind();
    _openedIndex = index;
    _acceptErrors = true;
    final stopping = previous.stop().catchError((Object _) {});
    if (previousPlan != null) unawaited(_release(previousPlan.session));
    danmaku.setPlan(plan);
    _notify();
    _syncDanmaku();
    try {
      await _limitCache(next, false);
      await _prepareVolumeMax(next);
      await next.setVolume(clampVolume(volume, boost: volumeBoost));
      await _setRate(_rate);
      await stopping;
      await _selectAudio(next, true);
      await _applySubtitles(next, plan);
      if (_current(ticket) && _foreground && _playIntent) await next.play();
    } catch (_) {
      if (_current(ticket)) _queueRecovery('open_exception');
    }
  }

  void _prime() {
    if (_closed || !_preloader.ready || !store.playbackPreferences.preload) {
      return;
    }
    final next = _index + 1;
    if (next >= detail.episodes.length) {
      _primeNextSeason();
      return;
    }
    final queue = _queuePlayer;
    if (queue != null) {
      if (_queuedIndex >= 0 ||
          _sleepAtEpisodeEnd ||
          !_autoAdvance ||
          !ready ||
          _openedIndex != _index) {
        return;
      }
      final plan = _preloader.take(
        detail.drama,
        detail.episodes[next],
        quality: _quality,
        online: _online,
      );
      if (plan == null) return;
      final tag = 'ep:$next:${++_queueSequence}';
      _queuedIndex = next;
      _queuedPlan = plan;
      _queuedTag = tag;
      _queuedAt = DateTime.now();
      unawaited(
        (queue is IOSMpvQueuePlayer
                ? queue.setNextPlan(plan, tag: tag)
                : queue.setNextItem(
                    _mediaUrl(player, plan),
                    headers: plan.headers,
                    tag: tag,
                    cacheKey: _cacheKey(detail.drama, detail.episodes[next]),
                    preCache: store.playbackPreferences.preload,
                    subtitles: plan.subtitles,
                  ))
            .then((_) {
              if (queue is IOSMpvQueuePlayer && _queuedTag == tag) {
                _diary('[Play] mpv 下一集已提前入队 index=$next');
                unawaited(
                  _recordVideoDiagnostic(
                    'queue ready index=$next prefetched_bytes=${plan.prefetchedBytes} mpv=${queue.runtimeVersion}',
                  ).catchError((Object _) {}),
                );
              }
            })
            .catchError((Object error) {
              unawaited(
                _recordVideoDiagnostic(
                  'queue failed index=$next error=${_diagnostic(error)}',
                ).catchError((Object _) {}),
              );
              if (_queuedTag == tag) {
                _queueRetryAt = DateTime.now().add(const Duration(seconds: 30));
                _dropQueuedNext();
              }
            }),
      );
      return;
    }
    final standby = _standby;
    if (standby == null ||
        _standbyIndex >= 0 ||
        store.playbackPreferences.preopen == false) {
      return;
    }
    _standbyIndex = next;
    final plan = _preloader.take(
      detail.drama,
      detail.episodes[next],
      quality: _quality,
      online: _online,
    );
    if (plan == null) {
      _standbyIndex = -1;
      return;
    }
    _standbyPlan = plan;
    _standbySeasonId = detail.drama.id;
    unawaited(
      _open(standby, plan, drama: detail.drama, episode: detail.episodes[next]),
    );
  }

  /// 本季最后一集时，把下一季第 1 集提前备好：一口气跨季连播，
  /// 播完直接接上，不走换季加载。队列播放器（Exo/iOS）排进播放
  /// 队列，standby 播放器（mpv）预开，两种都与同季切集同路。
  void _primeNextSeason() {
    final season = detail.nextSeason;
    final cached = _nextSeasonDetail;
    if (season == null ||
        cached == null ||
        cached.drama.id != season.drama.id ||
        cached.episodes.isEmpty ||
        !ready ||
        _openedIndex != _index) {
      return;
    }
    // 记住的播放线路优先，与手动换季一致；排队的首集必须来自该线路。
    final remembered = store.playLineOf(season.drama.id);
    final line = cached.playLines
        .where((item) => item.id == remembered)
        .firstOrNull;
    final seasonDetail = DramaDetail(
      cached.drama,
      line?.episodes ?? cached.episodes,
      warning: cached.warning,
      seasons: detail.seasons,
      playLines: cached.playLines,
      lineId: line?.id ?? cached.lineId,
    );
    if (seasonDetail.episodes.isEmpty) return;
    final queue = _queuePlayer;
    if (queue != null) {
      // 队列项可以早排：播放器自己决定何时缓冲下一项，不占解码器，
      // 不必等片尾 90 秒（等太晚计划槽位 2 分钟过期还要重解析）。
      if (_queuedIndex >= 0 ||
          _sleepAtEpisodeEnd ||
          !_autoAdvance ||
          store.playbackPreferences.preopen == false) {
        return;
      }
      final plan = _preloader.take(
        seasonDetail.drama,
        seasonDetail.episodes.first,
        quality: _quality,
        online: _online,
      );
      if (plan == null) return;
      final tag = 'season:${season.drama.id}:0:${++_queueSequence}';
      _queuedIndex = 0;
      _queuedPlan = plan;
      _queuedTag = tag;
      _queuedAt = DateTime.now();
      _queuedSeasonDetail = seasonDetail;
      _diary('[Play] ${season.label}首集已排入队列，跨季连播');
      unawaited(
        (queue is IOSMpvQueuePlayer
                ? queue.setNextPlan(plan, tag: tag)
                : queue.setNextItem(
                    _mediaUrl(player, plan),
                    headers: plan.headers,
                    tag: tag,
                    cacheKey: _cacheKey(
                      seasonDetail.drama,
                      seasonDetail.episodes.first,
                    ),
                    preCache: store.playbackPreferences.preload,
                    subtitles: plan.subtitles,
                  ))
            .catchError((Object error) {
              if (_queuedTag == tag) {
                _queueRetryAt = DateTime.now().add(const Duration(seconds: 30));
                _dropQueuedNext();
              }
            }),
      );
      return;
    }
    final standby = _standby;
    final state = player.state;
    if (!state.playing ||
        state.buffering ||
        state.duration <= Duration.zero ||
        state.position < state.duration - const Duration(seconds: 90)) {
      return;
    }
    if (standby == null ||
        _standbyIndex >= 0 ||
        store.playbackPreferences.preopen == false) {
      return;
    }
    _standbyIndex = 0;
    final plan = _preloader.take(
      seasonDetail.drama,
      seasonDetail.episodes.first,
      quality: _quality,
      online: _online,
    );
    if (plan == null) {
      _standbyIndex = -1;
      return;
    }
    _standbyPlan = plan;
    _standbySeasonId = season.drama.id;
    unawaited(
      _open(
        standby,
        plan,
        drama: seasonDetail.drama,
        episode: seasonDetail.episodes.first,
      ),
    );
  }

  void _handleQueueTransition(({String tag, bool auto}) event) {
    if (_closed || _queuedPlan == null || event.tag != _queuedTag) return;
    if (player.platform is IOSMpvQueuePlayer) {
      _diary('[Play] mpv 队列切集 index=$_queuedIndex auto=${event.auto}');
      unawaited(
        _recordVideoDiagnostic(
          'queue transition index=$_queuedIndex auto=${event.auto}',
        ).catchError((Object _) {}),
      );
    }
    _commitQueuedTransition(index: _queuedIndex, playWhenReady: _playIntent);
  }

  void _commitQueuedTransition({
    required int index,
    required bool playWhenReady,
  }) {
    final plan = _queuedPlan;
    if (plan == null || _closed) return;
    _queueRetryAt = DateTime(2000);
    final previousPlan = _plan;
    // 手动切集（advance）与自动连播一样先存上一集进度；
    // player 位置已切到下一集时靠 _effectivePosition 的
    // 异常回落保护取续播点。
    unawaited(saveProgress());
    _queuedPlan = null;
    _queuedIndex = -1;
    _queuedTag = '';
    final seasonDetail = _queuedSeasonDetail;
    _queuedSeasonDetail = null;
    if (seasonDetail != null) {
      // 跨季：整表换成新季，后续预载/选集/进度都按新季走。
      detail = seasonDetail;
      _nextSeasonDetail = null;
      _nextSeasonLoading = false;
      _triedLines.clear();
      _triedSources.clear();
      _diary('[Play] 已跨季连播到 ${seasonDetail.drama.title}');
    }
    _preloader.pause();
    ++_generation;
    _seekSequence++;
    _seekWatchdog?.cancel();
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    _recovery.reset();
    _playIntent = playWhenReady;
    _resumePosition = 0;
    _seekAllowDropUntil = null;
    _openedAt = 0;
    _index = index;
    _openedIndex = index;
    _audioDetected = false;
    _resetSkip();
    _error = null;
    _clearFallbackMark();
    _localFailure = false;
    _loginRequired = false;
    _verifyRequired = false;
    _loading = false;
    _plan = plan;
    _acceptErrors = true;
    if (previousPlan != null) unawaited(_release(previousPlan.session));
    unawaited(_applySubtitles(player, plan));
    danmaku.setPlan(plan);
    _notify();
    _syncDanmaku();
  }

  void _dropQueuedNext() {
    _queuedSeasonDetail = null;
    final plan = _queuedPlan;
    final hadQueued =
        _queuedIndex >= 0 || plan != null || _queuedTag.isNotEmpty;
    _queuedPlan = null;
    _queuedIndex = -1;
    _queuedTag = '';
    if (hadQueued) {
      unawaited(_queuePlayer?.clearNextItem().catchError((Object _) {}));
    }
    if (plan != null) unawaited(_release(plan.session));
  }

  Future<void> _open(
    Player standby,
    PlaybackPlan plan, {
    Drama? drama,
    Episode? episode,
  }) async {
    try {
      await _configure(standby, plan);
      await _limitCache(standby, true);
      await _selectAudio(standby, false);
      await standby.open(
        Media(
          plan.url,
          httpHeaders: plan.headers,
          extras: drama != null && episode != null
              ? {
                  'cacheKey': _cacheKey(drama, episode),
                  'preCache': store.playbackPreferences.preload,
                  if (plan.subtitles.isNotEmpty)
                    'subtitles': [
                      for (final subtitle in plan.subtitles) subtitle.toJson(),
                    ],
                }
              : null,
        ),
        play: false,
      );
      await _applySubtitles(standby, plan);
    } catch (_) {
      if (identical(_standbyPlan, plan)) _dropStandby();
      return;
    }
    if (_closed || !identical(_standbyPlan, plan)) return;
    _standbyOpen = true;
    _standbyAt = DateTime.now();
    _notify();
  }

  void _dropStandby() {
    _cancelStandbyIdle();
    _standbySeasonId = '';
    final plan = _standbyPlan;
    final opened = _standbyOpen || plan != null;
    _standbyPlan = null;
    _standbyIndex = -1;
    _standbyOpen = false;
    if (opened) unawaited(_standby?.stop().catchError((Object _) {}));
    if (plan != null) unawaited(_release(plan.session));
  }

  Future<void> _limitCache(Player target, bool limited) async {
    final platform = target.platform;
    if (platform is! NativePlayer) return;
    // 待机预播限 16MiB 防双路占内存；正式接管后放到 128MiB，配合 large
    // 档 120 秒预读，快进/换段有库存可顶，不至于一卡一卡。
    await platform.setProperty(
      'demuxer-max-bytes',
      '${(limited ? 16 : 128) * 1024 * 1024}',
    );
  }

  Future<int?> networkSpeed() async {
    final platform = player.platform;
    if (_closed || local) return null;
    if (platform is! NativePlayer && platform is! SeamlessQueuePlayer) {
      return null;
    }
    if (_speedReading || _loading || !_foreground || !player.state.playing) {
      return _networkSpeed;
    }
    final resumeAt = _speedResumeAt;
    if (resumeAt != null) {
      final progressed =
          player.state.position > resumeAt + const Duration(milliseconds: 500);
      if (!progressed && DateTime.now().isBefore(_speedResumeDeadline!)) {
        return _networkSpeed;
      }
      _speedResumeAt = null;
      _speedResumeDeadline = null;
    }
    if (player.state.buffering) return _networkSpeed;
    _speedReading = true;
    try {
      final int? speed;
      if (platform is SeamlessQueuePlayer) {
        speed = await (platform as SeamlessQueuePlayer)
            .networkSpeedBytesPerSecond();
      } else {
        final value = await (platform as NativePlayer).getProperty(
          'cache-speed',
        );
        speed = double.tryParse(value)?.round();
      }
      if (speed != null) _networkSpeed = speed;
      return _networkSpeed;
    } catch (_) {
      return _networkSpeed;
    } finally {
      _speedReading = false;
    }
  }

  /// 从播放地址里提取主机名，供诊断日志对照直连/代理结论。
  String _diagHost(String? address) {
    if (address == null || address.isEmpty) return 'unknown';
    final uri = Uri.tryParse(address);
    if (uri == null) return 'unknown';
    return uri.host.isEmpty ? address : uri.host;
  }

  /// 字节/秒格式化成 KB/s 或 MB/s。
  String _fmtSpeed(int? bytesPerSec) {
    if (bytesPerSec == null) return '—';
    if (bytesPerSec < 1024) return '${bytesPerSec}B/s';
    if (bytesPerSec < 1024 * 1024) {
      return '${(bytesPerSec / 1024).toStringAsFixed(1)}KB/s';
    }
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(2)}MB/s';
  }

  /// 读取代理状态，刷新路由标签/节点名，并算两桶流量增量速度。
  Future<void> _refreshProxyDiag() async {
    ProxyAgentState proxy;
    try {
      proxy = await repository.proxyAgentStatus();
    } catch (_) {
      return;
    }
    _diagProxyNode = proxy.selectedName;
    final on = proxy.enabled && proxy.running && proxy.port > 0;

    // 先算两桶流量增量：计数器在会话切换/重置时会清零，出现负值说明
    // 基线已失效，本次放弃差值速度、只刷新基线，避免日记里出现负速度。
    final now = DateTime.now();
    final last = _lastTrafficAt;
    int? pDownS, dDownS;
    bool baselineReset = false;
    if (last != null) {
      final seconds = now.difference(last).inMilliseconds / 1000;
      if (seconds > 0.5 &&
          _lastProxyUp != null &&
          _lastProxyDown != null &&
          _lastDirectUp != null &&
          _lastDirectDown != null) {
        final pUp = proxy.proxyUp - _lastProxyUp!;
        final pDn = proxy.proxyDown - _lastProxyDown!;
        final dUp = proxy.directUp - _lastDirectUp!;
        final dDn = proxy.directDown - _lastDirectDown!;
        if (pUp < 0 || pDn < 0 || dUp < 0 || dDn < 0) {
          baselineReset = true;
        } else {
          final pUpS = (pUp / seconds).round();
          pDownS = (pDn / seconds).round();
          final dUpS = (dUp / seconds).round();
          dDownS = (dDn / seconds).round();
          _diagTrafficLine =
              '代理↑${_fmtSpeed(pUpS)}↓${_fmtSpeed(pDownS)} '
              '直连↑${_fmtSpeed(dUpS)}↓${_fmtSpeed(dDownS)}';
        }
      }
    }

    if (!proxy.enabled) {
      _diagRouteLabel = '直连(代理关闭)';
    } else if (!on) {
      _diagRouteLabel = '直连(代理未监听)';
    } else {
      // 标签优先按当前播放窗口两桶下行增量占比判定（哪桶在喂这块片子），
      // 避免全局最近一条连接把直连的片子误标成代理；增量太小或两桶接近时，
      // 再退回内核最近分流结论与模式口径。
      final pDn = pDownS ?? 0;
      final dDn = dDownS ?? 0;
      if (pDn + dDn < 64) {
        _labelFromLastRouteOrMode(proxy);
      } else if (pDn > dDn * 2) {
        _diagRouteLabel = '代理(节点)';
        if (proxy.lastRouteNode.isNotEmpty) {
          _diagProxyNode = proxy.lastRouteNode;
        }
      } else if (dDn > pDn * 2) {
        _diagRouteLabel = '直连(本地直连)';
      } else {
        _labelFromLastRouteOrMode(proxy);
      }
    }

    _lastProxyUp = proxy.proxyUp;
    _lastProxyDown = proxy.proxyDown;
    _lastDirectUp = proxy.directUp;
    _lastDirectDown = proxy.directDown;
    _lastTrafficAt = now;
    if (baselineReset) _diagTrafficLine = '';
  }

  /// 增量不足以判定主桶时，按内核最近分流结论，再退回连接模式口径。
  void _labelFromLastRouteOrMode(ProxyAgentState proxy) {
    if (proxy.lastRouteVia == 'direct') {
      _diagRouteLabel = '直连(本地直连)';
    } else if (proxy.lastRouteVia == 'proxy') {
      _diagRouteLabel = '代理(节点)';
      if (proxy.lastRouteNode.isNotEmpty) {
        _diagProxyNode = proxy.lastRouteNode;
      }
    } else {
      switch (proxy.mode) {
        case 'direct':
          _diagRouteLabel = '直连(规则直连)';
        case 'global':
          _diagRouteLabel = '代理(全局→节点)';
        default:
          _diagRouteLabel = '代理(规则分流)';
      }
    }
  }

  /// 首个画面帧：记起播耗时并落一条起播诊断。
  void _checkFirstFrame() {
    if (_closed || _firstFrameAt != null) return;
    final state = player.state;
    if (!state.playing || state.buffering || state.position <= Duration.zero) {
      return;
    }
    _firstFrameAt = DateTime.now();
    final started = _playStartedAt;
    final elapsed = started == null
        ? null
        : _firstFrameAt!.difference(started).inMilliseconds / 1000;
    // 分段耗时：解析取链（点播放→plan 返回）、open 建立、首帧（open 返回→出画）。
    final resolveMs = _resolvedAt == null || started == null
        ? null
        : _resolvedAt!.difference(started).inMilliseconds / 1000;
    final openMs = _resolvedAt == null || _openReturnedAt == null
        ? null
        : _openReturnedAt!.difference(_resolvedAt!).inMilliseconds / 1000;
    final frameMs = _openReturnedAt == null
        ? null
        : _firstFrameAt!.difference(_openReturnedAt!).inMilliseconds / 1000;
    final plan = _plan;
    final address = plan?.decryptedUrl.isNotEmpty == true
        ? plan!.decryptedUrl
        : plan?.url ?? '';
    unawaited(() async {
      final speed = await networkSpeed();
      await _refreshProxyDiag();
      _recordVideoDiagnostic(
        '起播 总耗时=${elapsed == null ? "?" : "${elapsed.toStringAsFixed(2)}s"} '
        '解析=${resolveMs == null ? "?" : "${resolveMs.toStringAsFixed(2)}s"} '
        'open=${openMs == null ? "?" : "${openMs.toStringAsFixed(2)}s"} '
        '首帧=${frameMs == null ? "?" : "${frameMs.toStringAsFixed(2)}s"} '
        '集=${_index + 1} '
        '线路=${(plan?.routeIndex ?? 0) + 1}/${plan?.routeCount ?? 1} '
        'host=${_diagHost(address)} 路由=$_diagRouteLabel 节点=$_diagProxyNode '
        '首速=${_fmtSpeed(speed)}',
      );
    }());
  }

  /// 先开后播：open 时保持暂停，等视频轨就绪再统一放，避免音频先出声、画面晚出。
  /// 仅 iOS mpv 主引擎、前台、有意向、非听剧/隐藏时启用；其余沿用原起播。
  void _armReadyPlay(Player target, int ticket) {
    void clear() {
      _readyPlayTimer?.cancel();
      _readyPlayTimer = null;
      unawaited(_readyPlaySub?.cancel());
      _readyPlaySub = null;
      unawaited(_readyPlayParamsSub?.cancel());
      _readyPlayParamsSub = null;
      _readyHasTrack = false;
      _readyHasParams = false;
    }

    Future<void> beginPlay() async {
      if (!_current(ticket)) return clear();
      clear();
      unawaited(target.play());
    }

    void tryPlay() {
      if (!_current(ticket)) return;
      if (_readyHasTrack && _readyHasParams) {
        unawaited(beginPlay());
      }
    }

    // 视频轨在解复用/轨道探测阶段就会上报，早于首帧上屏；仅据此解除暂停，
    // 会让音频先喂进出声、画面滞后。这里同时等视频流参数（宽高）就绪，
    // 让视频解码管线先起跑，缩小出声与出画的间隔。
    _readyPlaySub = target.stream.tracks.listen((tracks) {
      if (!_current(ticket)) return;
      _readyHasTrack = _hasVideoTrack(tracks);
      tryPlay();
    });
    _readyPlayParamsSub = target.stream.videoParams.listen((params) {
      if (!_current(ticket)) return;
      _readyHasParams = videoDisplaySize(params) != null;
      tryPlay();
    });
    // 兜底：就绪信号迟迟不到，也强制起播，避免长时间无声。
    _readyPlayTimer = Timer(const Duration(seconds: 4), () => beginPlay());
  }

  void _clearReadyPlay() {
    _readyPlayTimer?.cancel();
    _readyPlayTimer = null;
    unawaited(_readyPlaySub?.cancel());
    _readyPlaySub = null;
    unawaited(_readyPlayParamsSub?.cancel());
    _readyPlayParamsSub = null;
    _readyHasTrack = false;
    _readyHasParams = false;
  }

  Future<void> _selectAudio(Player target, bool enabled) async {
    final platform = target.platform;
    if (platform is! NativePlayer || (!Platform.isIOS && !Platform.isLinux)) {
      return;
    }
    await platform.setProperty('aid', enabled ? 'auto' : 'no');
  }

  void _clearFallbackMark() {
    _fallbackNote = null;
    _fallbackEngineLabel = null;
  }

  Future<void> _fallbackEngine(String reason) async {
    final create = _nativeFallback;
    if (_closed || _engineFellBack || create == null || _queuePlayer == null) {
      return;
    }
    final ticket = ++_generation;
    _engineFellBack = true;
    _acceptErrors = false;
    _pendingError = false;
    _errorTimer?.cancel();
    final position = currentPosition;
    final plan = _plan;
    final previous = _player;
    final previousPlatform = previous.platform;
    final engineLabel = previousPlatform is IOSAvPlayer
        ? 'avplayer'
        : previousPlatform is AndroidExoPlayer
            ? 'exoplayer'
            : 'native';
    _fallbackEngineLabel = engineLabel;
    _fallbackNote = engineLabel == 'avplayer'
        ? tr('系统播放器播放失败，已切换 mpv')
        : tr('ExoPlayer 播放失败，已切换 mpv');
    _diary('[Play] $engineLabel 播放失败（$reason），改用 mpv 继续播放');
    onEngineFellBack?.call(engineLabel, reason);
    _dropQueuedNext();
    _dropStandby();
    final next = create();
    _player = next;
    _bind();
    _notify();
    var failed = false;
    try {
      await _prepareVolumeMax(next);
      await next.setVolume(clampVolume(_unmutedVolume, boost: volumeBoost));
      if (!_current(ticket)) return;
      if (plan != null) {
        await _configure(next, plan);
        if (!_current(ticket)) return;
        await _limitCache(next, !_engaged);
        if (!_current(ticket)) return;
        await next.open(
          Media(
            _mediaUrl(next, plan),
            httpHeaders: plan.headers,
            start: position > 0
                ? Duration(milliseconds: (position * 1000).round())
                : null,
            extras: _mediaExtras(
              'ep:$_index:${++_queueSequence}',
              detail.drama,
              detail.episodes[_index],
              plan: plan,
            ),
          ),
          play: _foreground && _playIntent,
        );
        if (!_current(ticket)) return;
        _openedIndex = _index;
        _health.reset();
        await _applySubtitles(next, plan);
        await _setRate(_rate);
        if (!_current(ticket)) return;
        _loading = false;
        danmaku.setPlan(plan);
        _syncDanmaku();
      }
    } catch (_) {
      failed = true;
      if (_current(ticket)) {
        _acceptErrors = true;
        _syncHealthTimer();
        _queueRecovery('engine_fallback');
      }
    } finally {
      unawaited(previous.dispose().catchError((Object _) {}));
    }
    if (failed || !_current(ticket)) return;
    _acceptErrors = true;
    _notify();
  }

  void start(int index, {double position = 0}) {
    if (!_usable) return;
    final wasEngaged = _engaged;
    _engaged = true;
    // 预开句柄此时才真正成为当前播放，注册 CurrentPlayback
    // （预览会话由注册方守卫挡下）。
    onEngaged?.call();
    if (index != _index ||
        (position - _openedAt).abs() > .5 ||
        _error != null) {
      unawaited(play(index, position: position));
      return;
    }
    _playIntent = true;
    if (!wasEngaged) unawaited(_limitCache(player, false));
    if (ready) unawaited(player.play());
    _notify();
  }

  Future<void> retry() {
    _triedLines.clear();
    _triedSources.clear();
    return play(_index, position: currentPosition, playWhenReady: true);
  }

  Future<void> retryFromStart() {
    _triedLines.clear();
    _triedSources.clear();
    return play(_index);
  }

  Future<void> switchOnline() {
    _online = true;
    return retry();
  }

  /// 报错浮层能不能给手动换源入口：本地/直连/需登录
  /// 换站没意义，其余（包括失败模式关闭时）都给——手动点
  /// 就是明确同意，不受自动换线/换站开关限制。
  bool get canSwitchSourceManually =>
      !preview && !directPlayback && !_localFailure && !_loginRequired;

  /// 手动换源：聚搜同名剧换到其他站点同集续播（与自动换站
  /// 同一路径）。找不到可用站点时恢复报错态，不留空白页。
  Future<void> switchSourceManually() async {
    if (!canSwitchSourceManually || _switchingSource) return;
    final error = _error;
    _triedLines.clear();
    _triedSources.clear();
    final ok = await _switchSourceAuto(currentPosition, _generation);
    if (ok || _closed) return;
    _loading = false;
    _error = error ?? tr('其他站源没有找到同名剧');
    _notify();
  }

  Future<bool> next() async {
    if (hasNext) {
      await play(_index + 1);
      return true;
    }
    // 本季最后一集：下一集就是下一季首集。已排进队列时 play(0)
    // 会命中队列无缝切过去；没排上则走换季加载。
    if (detail.nextSeason == null) return false;
    if (_queuedSeasonDetail != null && _queuedIndex == 0 && !_online) {
      await play(0);
    } else {
      // standby 已预开下一季首集时 _switchSeason 会保留它直接 swap。
      await _playNextSeason();
    }
    return true;
  }

  Future<bool> previous() async {
    if (!hasPrevious) return false;
    await play(_index - 1);
    return true;
  }

  void togglePlayback() {
    // 加载中 player.state.playing 还不是意图：点暂停/播放要翻
    // _playIntent，open 时按意图决定播停。此前 toggle 在
    // !ready 时被静默吞掉，加载完仍擅自开播。
    if (!ready && _loading && _error == null) {
      if (!_usable) return;
      _playIntent = !_playIntent;
      _notify();
      return;
    }
    _setPlaying(!player.state.playing, toggle: true);
  }

  void setPlaying(bool playing) => _setPlaying(playing);

  void _setPlaying(bool playing, {bool toggle = false}) {
    if (!_usable) return;
    if (!ready) {
      if (!toggle && _loading && _error == null && _playIntent != playing) {
        _playIntent = playing;
        _notify();
      }
      return;
    }
    endBoost();
    _playIntent = playing;
    _health.reset();
    if (_playIntent) {
      _cancelStandbyIdle();
      final paused = _takePausedSeconds();
      if (paused >= 5) _diary('[Play] 恢复播放，已暂停 $paused 秒');
      if (!local && paused >= 5) _armResumeWatchdog();
      _holdNetworkSpeed();
    } else {
      _cancelResumeWatchdog();
      _pausedSince = DateTime.now();
      _scheduleStandbyIdle();
    }
    if (_playIntent && player.state.completed) {
      unawaited(play(_index));
      return;
    }
    if (_playIntent && _staleAudio) {
      _staleAudio = false;
      final position = _effectivePosition(player.state.position);
      if (player.state.duration > Duration.zero && position > Duration.zero) {
        final target = player;
        final generation = _generation;
        unawaited(
          target
              .seek(position)
              .then((_) async {
                if (_current(generation) &&
                    _playIntent &&
                    !target.state.playing) {
                  await target.play();
                }
              })
              .catchError((Object _) {}),
        );
      } else {
        unawaited(player.play());
      }
    } else if (toggle) {
      unawaited(player.playOrPause());
    } else {
      unawaited(playing ? player.play() : player.pause());
    }
    if (!_playIntent) unawaited(saveProgress());
    _syncDanmaku();
    _notify();
  }

  int _takePausedSeconds() {
    final since = _pausedSince;
    _pausedSince = null;
    if (since == null) return 0;
    return DateTime.now().difference(since).inSeconds;
  }

  void _armResumeWatchdog() {
    _cancelResumeWatchdog();
    final position = player.state.position;
    _resumeTimer = Timer(const Duration(seconds: 5), () {
      _resumeTimer = null;
      if (_closed || !_playIntent) return;
      final current = player.state.position;
      if (current > position) return;
      if (current != position &&
          _isUnexpectedPositionDrop(current) &&
          current > const Duration(seconds: 1)) {
        return;
      }
      _diary('[Play] 恢复后 5 秒没有进展，重新加载当前集');
      unawaited(_reviveCurrent());
    });
  }

  void _cancelResumeWatchdog() {
    _resumeTimer?.cancel();
    _resumeTimer = null;
  }

  Future<void> _reviveCurrent() =>
      _reopen(Duration(milliseconds: (_resumePosition * 1000).round()));

  Future<void> _reopen(Duration target) async {
    final position = target.inMilliseconds / 1000;
    final generation = _generation;
    final index = _index;
    final plan = _plan;
    if (plan == null || plan.local || plan.url.isEmpty) {
      if (!local) await play(index, position: position);
      return;
    }
    var failed = false;
    // 与 play() 的 open 同走 _serialize 且核对 generation：
    // 看门狗触发重开时用户可能已切集，不串行会与新集 open
    // 交错、把旧集画面盖回新集，_openedIndex 还错记成新集。
    await _serialize(() async {
      if (!_current(generation) || !identical(_plan, plan)) return;
      _resumePosition = position;
      _seekAllowDropUntil = null;
      try {
        _health.reset();
        _staleAudio = false;
        await player.open(
          Media(
            _mediaUrl(player, plan),
            httpHeaders: plan.headers,
            start: position > 0
                ? Duration(milliseconds: (position * 1000).round())
                : null,
            extras: _mediaExtras(
              'ep:$index:${++_queueSequence}',
              detail.drama,
              detail.episodes[index],
              plan: plan,
            ),
          ),
          play: _foreground && _playIntent,
        );
        if (!_current(generation)) return;
        await _applySubtitles(player, plan);
        _dropQueuedNext();
        _openedIndex = index;
      } catch (_) {
        failed = true;
      }
    });
    // play() 内部也要 _serialize，必须在串行段外调用防自锁。
    if (failed && _current(generation)) {
      await play(index, position: position);
    }
  }

  void _scheduleStandbyIdle() {
    _cancelStandbyIdle();
    if (_standby == null) return;
    _standbyIdleTimer = Timer(const Duration(minutes: 1), () {
      _standbyIdleTimer = null;
      // 报错停下时 _playIntent 可能仍为真，同样要释放；
      // 已重试恢复播放（无 error 且有播放意图）才保留。
      if (_closed || (_playIntent && _error == null) || _standbyIndex < 0) {
        return;
      }
      _dropStandby();
    });
  }

  void _cancelStandbyIdle() {
    _standbyIdleTimer?.cancel();
    _standbyIdleTimer = null;
  }

  Future<bool> seekTo(Duration target) async {
    if (!_usable || !ready) return false;
    // 显式拖动后不再按续播点预置片尾跳过（见 _checkSkip）。
    _outroResumeCheckPending = false;
    _cancelResumeWatchdog();
    final ticket = ++_seekSequence;
    final generation = _generation;
    final previousResume = _resumePosition;
    _resumePosition = target.inMilliseconds / 1000;
    _seekAllowDropUntil = DateTime.now().add(const Duration(seconds: 3));
    danmaku.beginSeek();
    var succeeded = false;
    try {
      await player.seek(target);
      succeeded = true;
    } catch (error) {
      if (!_closed && ticket == _seekSequence && generation == _generation) {
        _resumePosition = previousResume;
        _seekAllowDropUntil = null;
      }
      _diary('[Play] 跳转失败 目标=${target.inSeconds}s：$error');
    } finally {
      if (!_closed && ticket == _seekSequence && generation == _generation) {
        danmaku.endSeek(succeeded ? target : player.state.position);
      }
    }
    if (succeeded && ticket == _seekSequence) _watchSeek(target);
    return succeeded;
  }

  void _watchSeek(Duration target) {
    _seekWatchdog?.cancel();
    final ticket = _seekSequence;
    Duration? settled;
    _seekWatchdog = Timer(const Duration(milliseconds: 2500), () {
      if (!_seekWatchStillValid(ticket)) return;
      settled = player.state.position;
      _seekWatchdog = Timer(const Duration(milliseconds: 2500), () {
        _seekWatchdog = null;
        if (!_seekWatchStillValid(ticket)) return;
        final position = player.state.position;
        if ((position - target).abs() <= const Duration(seconds: 2)) return;
        if (position > settled! + const Duration(milliseconds: 800)) return;
        _diary(
          '[Play] 跳转未生效 目标=${target.inSeconds}s '
          '位置=${position.inSeconds}s，重新打开当前线路',
        );
        unawaited(_reopen(target));
      });
    });
  }

  bool _seekWatchStillValid(int ticket) =>
      !_closed &&
      ticket == _seekSequence &&
      _playIntent &&
      _foreground &&
      !_loading &&
      _error == null;

  Duration? seekBy(int seconds) {
    final duration = player.state.duration;
    if (!ready || duration <= Duration.zero) return null;
    final base = _effectivePosition(player.state.position);
    final target = Duration(
      milliseconds: (base.inMilliseconds + seconds * 1000).clamp(
        0,
        duration.inMilliseconds,
      ),
    );
    unawaited(seekTo(target));
    return target;
  }

  Future<void> _setRate(double value) {
    _rates = _rates
        .catchError((Object _) {})
        .then((_) => player.setRate(value));
    return _rates.catchError((Object _) {});
  }

  void beginBoost() {
    if (!ready || _boostTimer != null || _boosting) return;
    _boostTimer = Timer(const Duration(milliseconds: 350), () {
      _boostTimer = null;
      if (_closed ||
          !ready ||
          !player.state.playing ||
          player.state.completed) {
        return;
      }
      _boosting = true;
      unawaited(_setRate(_rate));
      _notify();
    });
  }

  void holdBoost() {
    if (!_usable || _boosting) return;
    _boostTimer?.cancel();
    _boostTimer = null;
    _boosting = true;
    unawaited(_setRate(_rate));
    _notify();
  }

  void setBoostLocked(bool locked) {
    if (_boostLocked == locked) return;
    if (locked) {
      holdBoost();
      _boostLocked = true;
      _notify();
    } else {
      _boostLocked = false;
      endBoost();
      _notify();
    }
  }

  void setLocked(bool locked) {
    if (_locked == locked) return;
    _locked = locked;
    _notify();
  }

  bool endBoost() {
    if (_boostLocked) return false;
    final boosted = _boosting;
    _boostTimer?.cancel();
    _boostTimer = null;
    _boosting = false;
    if (boosted) {
      unawaited(_setRate(_speed));
      _notify();
    }
    return boosted;
  }

  void setVolume(double value) {
    final volume = clampVolume(value, boost: volumeBoost);
    if (volume > 0) {
      _unmutedVolume = volume;
      _volumeTimer?.cancel();
      _volumeTimer = Timer(const Duration(milliseconds: 500), _saveVolume);
    }
    _applyVolume(volume);
  }

  void _saveVolume() {
    _volumeTimer = null;
    unawaited(store.setPlayerVolume(_unmutedVolume).catchError((Object _) {}));
  }

  /// mpv 默认 volume-max=130，先放开到 200 才能真正超过；ExoPlayer
  /// 路径由原生 LoudnessEnhancer 提供增益，不走这里。
  Future<void> _prepareVolumeMax(Player target) async {
    final platform = target.platform;
    if (platform is! NativePlayer || !_volumeMaxReady.add(target)) return;
    try {
      await platform.setProperty('volume-max', '${volumeBoostMax.round()}');
    } catch (_) {
      _volumeMaxReady.remove(target);
    }
  }

  void _applyVolume(double volume) {
    if (!player.state.playing) _staleAudio = true;
    final target = player;
    if (target.platform is NativePlayer && !_volumeMaxReady.contains(target)) {
      unawaited(
        _prepareVolumeMax(target)
            .then((_) => target.setVolume(volume))
            .catchError((Object _) {}),
      );
    } else {
      unawaited(target.setVolume(volume));
    }
  }

  void _syncVolumeBoost() {
    if (_closed || volumeBoost) return;
    if (_unmutedVolume > 100) _unmutedVolume = 100;
    if (player.state.volume > 100) setVolume(100);
  }

  double changeVolume(double delta) {
    final volume = clampVolume(player.state.volume + delta, boost: volumeBoost);
    setVolume(volume);
    return volume;
  }

  double toggleMute() {
    final current = player.state.volume;
    if (current > 0) _unmutedVolume = current;
    final target = current > 0
        ? 0.0
        : clampVolume(_unmutedVolume, boost: volumeBoost);
    _applyVolume(target);
    return target;
  }

  Future<void> _savePreferences(PlaybackPreferences preferences) async {
    if (!_usable) throw StateError(tr('当前用户已变更'));
    await store.setPlaybackPreferences(preferences);
    if (!_usable) throw StateError(tr('当前用户已变更'));
  }

  Future<void> setSpeed(double rawValue) async {
    final value = clampCustomSpeed(rawValue);
    if (value == _speed) return;
    if (!_usable) throw StateError(tr('当前用户已变更'));
    // 先乐观生效再落盘：TV 左右键连发/滑杆连点时下一档的
    // 基数必须是刚设的值，等落盘完成才更新 _speed 会让
    // 快速连按全部算在同一档上、步进丢失。落盘串行化，
    // 避免两次写盘完成顺序颠倒把旧值写回去。
    final previous = _speed;
    _speed = value;
    _speedDirty = true;
    _notify();
    if (!_boosting) unawaited(_setRate(value));
    final preferences = _preferences;
    final write = _speedWrites
        .catchError((Object _) {})
        .then((_) => _savePreferences(preferences));
    _speedWrites = write;
    try {
      await write;
      if (_speed == value) _speedDirty = false;
    } catch (_) {
      if (!_closed && _speed == value) {
        _speed = previous;
        _speedDirty = false;
        _notify();
        if (!_boosting) unawaited(_setRate(previous));
      }
      rethrow;
    }
  }

  Future<void> setVideoFit(VideoFit value) async {
    if (value == _videoFit) return;
    final previous = _videoFit;
    _videoFit = value;
    _notify();
    try {
      await _savePreferences(_preferences);
    } catch (_) {
      if (_videoFit == value) {
        _videoFit = previous;
        _notify();
      }
      rethrow;
    }
  }

  Future<void> setQuality(int value) async {
    if (value == _quality) return;
    _qualityDirty = true;
    try {
      await _savePreferences(_preferences.copyWith(quality: value));
    } catch (_) {
      _qualityDirty = false;
      rethrow;
    }
    _quality = value;
    _qualityDirty = false;
    _preloader.clear();
    if (_plan?.local == true) {
      _dropStandby();
      _dropQueuedNext();
      _notify();
      return;
    }
    _notify();
    await play(
      _index,
      position: currentPosition,
      // 按播放意图而非瞬时 playing：加载中/缓冲中改清晰度
      // 不能把自动播放意图弄丢，暂停中也不能擅自开播。
      playWhenReady: _error != null || _playIntent,
    );
  }

  Future<void> toggleDanmaku() async {
    if (!danmakuSupported) return;
    final enabled = !_danmakuEnabled;
    await _savePreferences(_preferences.copyWith(danmaku: enabled));
    _danmakuEnabled = enabled;
    danmaku.setEnabled(enabled);
    _syncDanmaku();
    _notify();
  }

  Future<void> setDanmakuScale(double value) async {
    final scale = value.clamp(danmakuScaleMin, danmakuScaleMax);
    await _savePreferences(_preferences.copyWith(danmakuScale: scale));
    _notify();
  }

  Future<void> setDanmakuColor(int value) async {
    await _savePreferences(_preferences.copyWith(danmakuColor: value));
    _notify();
  }

  Future<void> setDanmakuOpacity(double value) async {
    final opacity = value.clamp(.1, 1.0);
    await _savePreferences(_preferences.copyWith(danmakuOpacity: opacity));
    _notify();
  }

  Future<void> setDanmakuBold(bool value) async {
    await _savePreferences(_preferences.copyWith(danmakuBold: value));
    _notify();
  }

  Future<void> setDanmakuStroke(double value) async {
    final stroke = value.clamp(danmakuStrokeMin, danmakuStrokeMax);
    await _savePreferences(_preferences.copyWith(danmakuStroke: stroke));
    _notify();
  }

  Future<void> setDanmakuShadow(double value) async {
    final shadow = value.clamp(danmakuShadowMin, danmakuShadowMax);
    await _savePreferences(_preferences.copyWith(danmakuShadow: shadow));
    _notify();
  }

  Future<void> setDanmakuSpeed(double value) async {
    final speed = value.clamp(danmakuSpeedMin, danmakuSpeedMax);
    await _savePreferences(_preferences.copyWith(danmakuSpeed: speed));
    _notify();
  }

  Future<void> setDanmakuCoverage(DanmakuCoverage value) async {
    await _savePreferences(_preferences.copyWith(danmakuCoverage: value));
    _notify();
  }

  Future<void> setDanmakuMerge(DanmakuMerge value) async {
    await _savePreferences(_preferences.copyWith(danmakuMerge: value));
    _notify();
  }

  Future<void> setDanmakuWords(List<String> words) async {
    final normalized = normalizeDanmakuWords(words);
    await _savePreferences(_preferences.copyWith(danmakuWords: normalized));
    _notify();
  }

  Future<void> setBackgroundPlayback(bool value) async {
    // 与存档值比，不与生效值比：听剧模式把生效值顶成开，
    // 拿生效值守卫会让关开关永远存不进去。
    if (value == store.playbackPreferences.backgroundPlayback) return;
    await _savePreferences(_preferences.copyWith(backgroundPlayback: value));
    _notify();
  }

  Future<void> setKeepPlayingOnExit(bool value) async {
    if (value == store.playbackPreferences.keepPlayingOnExit) return;
    await _savePreferences(_preferences.copyWith(keepPlayingOnExit: value));
    _notify();
  }

  /// 播放页调整片头/片尾：按剧记忆（优先于全局默认），立即生效。
  Future<void> setSkipSeconds({int? introSeconds, int? outroSeconds}) async {
    if (!_usable) throw StateError(tr('当前用户已变更'));
    final next = skipRule.copyWith(
      introSeconds: introSeconds,
      outroSeconds: outroSeconds,
    );
    await SkipMemory(store.preferences).save(detail.drama, next);
    // 调大片头/改片尾后允许本集按新值再触发一次。
    if (introSeconds != null &&
        introSeconds > player.state.position.inSeconds) {
      _skipIntroDone = false;
    }
    if (outroSeconds != null) _skipOutroDone = false;
    _notify();
    _checkSkip();
  }

  /// 清除本剧记忆，回到全局默认。
  Future<void> clearSkipMemory() async {
    if (!_usable) throw StateError(tr('当前用户已变更'));
    await SkipMemory(store.preferences).clear(detail.drama);
    _resetSkip();
    _notify();
    _checkSkip();
  }

  void setDocked(bool docked) {
    if (_closed || _docked == docked) return;
    _docked = docked;
    _syncVideoVisibility();
    _sync();
  }

  void setForeground(bool visible) {
    if (_closed) return;
    _setVisible(visible);
    final foreground = visible || _backgroundPlayback;
    if (_foreground == foreground) return;
    _diary(foreground ? '[Play] 应用回到前台' : '[Play] 应用不可见，暂停播放');
    _foreground = foreground;
    _health.reset();
    _sync();
    if (!foreground) {
      endBoost();
      _playIntent = false;
      _pausedSince = DateTime.now();
      _cancelResumeWatchdog();
      _cancelStandbyIdle();
      _dropStandby();
      _dropQueuedNext();
      _preloader.clear();
      unawaited(player.pause());
      unawaited(saveProgress());
      _notify();
    } else {
      _syncHealthTimer();
      _holdNetworkSpeed();
      if (_pendingError) _queueRecovery('foreground_pending_error');
    }
  }

  void _setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (!visible && _backgroundPlayback) {
      _diary('[Play] 应用不可见，后台继续播放');
    }
    if (!Platform.isIOS) return;
    if (visible) {
      _dropStandby();
      _preloader.clear();
    }
    _syncVideoVisibility();
  }

  void _syncVideoVisibility() {
    // 无条件按 _videoHidden 写 vid：非 iOS 关听剧时 _listenOnly
    // 已为 false，旧守卫会直接 return，vid=no 永远写不回 auto，
    // 永久黑屏。听剧全平台关视频轨省解码，iOS 后台隐藏同理。
    for (final target in [_player, ?_standby]) {
      final platform = target.platform;
      if (platform is! NativePlayer) continue;
      unawaited(
        platform
            .setProperty('vid', _videoHidden ? 'no' : 'auto')
            .catchError((Object _) {}),
      );
    }
  }

  Future<void> saveProgress({bool quiet = false}) async {
    if (preview ||
        !_engaged ||
        _openedIndex < 0 ||
        incognito ||
        store.profileEpoch != _epoch) {
      return;
    }
    final position =
        _effectivePosition(player.state.position).inMilliseconds / 1000;
    final duration = player.state.duration.inMilliseconds / 1000;
    if (position < .1) return;
    // 本地/网址直连不写观看历史（source 未注册本也会被 LocalStore 丢弃，
    // 这里显式隔离，防止以后注册同名站源时写脏历史）。
    if (directPlayback) return;
    final key = '${detail.drama.id}:$_openedIndex:$position:$duration';
    if (_savedProgressKey == key &&
        _saveWarning == null &&
        (quiet || !_savedQuietly)) {
      return;
    }
    final entry = WatchEntry(
      drama: repository.catalogUpdates.current(detail.drama),
      episode: detail.episodes[_openedIndex].number,
      position: position,
      duration: duration,
      updatedAt: DateTime.now(),
    );
    try {
      await store.saveWatch(entry, quiet: quiet);
      _savedProgressKey = key;
      _savedQuietly = quiet;
      if (_saveWarning != null) {
        _saveWarning = null;
        _notify();
      }
    } catch (_) {
      if (_saveWarning == null) {
        _saveWarning = tr('观看进度尚未保存，请检查存储空间后重试。');
        _notify();
      }
    }
  }

  @override
  void dispose() {
    if (_disposal != null) return;
    _disposal = _disposeSession();
    unawaited(_disposal);
    super.dispose();
  }

  Future<void> _disposeForAppExit() {
    dispose();
    return _disposal!;
  }

  Future<void> _disposeSession() async {
    final progress = saveProgress();
    _closed = true;
    _generation++;
    store.removeListener(_accessChanged);
    store.removeListener(_syncDanmakuOptions);
    store.removeListener(_syncVolumeBoost);
    store.removeListener(_syncMedia);
    MediaControls.instance.release(this);
    _saveTimer?.cancel();
    _saveTimer = null;
    _healthTimer?.cancel();
    _healthTimer = null;
    _errorTimer?.cancel();
    _boostTimer?.cancel();
    _stallTimer?.cancel();
    _seekWatchdog?.cancel();
    _volumeTimer?.cancel();
    _sleepTimer?.cancel();
    _standbyIdleTimer?.cancel();
    _resumeTimer?.cancel();
    _clearReadyPlay();
    if (_volumeTimer != null) _saveVolume();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    for (final subscription in _mpvLogSubscriptions) {
      unawaited(subscription.cancel());
    }
    danmaku.dispose();
    _preloader.dispose();
    final session = _plan?.session ?? '';
    unawaited(_release(session));
    final standbyPlan = _standbyPlan;
    if (standbyPlan != null) unawaited(_release(standbyPlan.session));
    final queuedPlan = _queuedPlan;
    if (queuedPlan != null) unawaited(_release(queuedPlan.session));
    final standby = _standby;
    unawaited(_loader.close().catchError((Object _) {}));
    try {
      await _operations.catchError((Object _) {});
      await _rates.catchError((Object _) {});
      try {
        await player.dispose().catchError((Object _) {});
      } finally {
        await standby?.dispose().catchError((Object _) {});
      }
      await progress.catchError((Object _) {});
    } finally {
      if (Platform.isMacOS || Platform.isLinux) {
        _exitTrackedSessions.remove(this);
      }
    }
  }
}
