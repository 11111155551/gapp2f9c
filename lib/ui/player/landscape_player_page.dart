import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../app_device.dart';
import '../../app_language.dart';
import '../../desktop_player_bindings.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../playback_session.dart';
import '../app_scope.dart';
import '../downloads/download_actions.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';
import '../widgets/contained_slider.dart';
import 'cast_page.dart';
import 'custom_speed_slider.dart';
import 'danmaku_overlay.dart';
import '../widgets/follow_button.dart';
import '../v3/v3_tokens.dart';
import 'episode_grid.dart';
import 'mini_player.dart';
import 'playback_handle.dart';
import 'playback_sheets.dart';
import 'player_home_button.dart';
import 'player_lock.dart';
import 'player_season_strip.dart';
import 'player_status.dart';
import 'fade_presence.dart';
import 'player_surface.dart';
import 'player_video.dart';
import 'swipe_controls.dart';
import 'window_fullscreen.dart';
import 'player_controls.dart';
import 'player_input.dart';
import 'portrait_player_page.dart';

enum _Panel { episodes, settings, speed, quality, fit }

class LandscapePlayerPage extends StatefulWidget {
  const LandscapePlayerPage({
    super.key,
    required this.store,
    required this.handle,
    this.onFullscreen,
    this.onMiniWindow,
    this.followSensor = true,
    this.startFullscreen = false,
    this.videoVisible = true,
  });
  final LocalStore store;
  final PlaybackHandle handle;
  final VoidCallback? onFullscreen;
  final bool followSensor;

  /// 入页即转横屏全屏；全屏返回直接退页，不落小窗页。
  final bool startFullscreen;
  final VoidCallback? onMiniWindow;
  final bool videoVisible;

  @override
  State<LandscapePlayerPage> createState() => _LandscapePlayerPageState();
}

class _LandscapePlayerPageState extends State<LandscapePlayerPage>
    with WidgetsBindingObserver {
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  final _links = {
    _Panel.speed: LayerLink(),
    _Panel.quality: LayerLink(),
    _Panel.fit: LayerLink(),
  };
  Player? _bound;
  Timer? _hideTimer;
  Timer? _tapTimer;
  Timer? _streakTimer;
  Timer? _seekTimer;
  Timer? _hintTimer;
  String _hint = '';
  bool? _full;
  bool _visible = true;
  bool _holding = false;
  bool _dragging = false;
  double? _seekValue;
  double? _seekTarget;
  int _streak = 0;
  int _streakTaps = 0;
  _Panel? _panel;
  int _sidePanelMount = 0;
  int _sheets = 0;
  bool _sidePanelShown = false;

  PlaybackSession get _session => widget.handle.session;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.startFullscreen) {
      _rotate(false);
    } else if (widget.onFullscreen == null && widget.followSensor) {
      unawaited(AppDevice.setPlayerOrientation(PlayerOrientation.auto));
    }
    _session.addListener(_bind);
    _bind();
    _scheduleHide();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final full = MediaQuery.orientationOf(context) == Orientation.landscape;
    if (full == _full) return;
    _full = full;
    _panel = null;
    _visible = true;
    _scheduleHide();
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        full ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ).catchError((Object _) {}),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _session.removeListener(_bind);
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _hideTimer?.cancel();
    _tapTimer?.cancel();
    _streakTimer?.cancel();
    _seekTimer?.cancel();
    _hintTimer?.cancel();
    if (_holding) _session.endBoost();
    if (widget.onFullscreen == null) {
      if (_full == true && desktopPlatform) {
        unawaited(setWindowFullScreen(false));
      }
      unawaited(AppDevice.releaseOrientation());
      unawaited(
        SystemChrome.setEnabledSystemUIMode(
          SystemUiMode.edgeToEdge,
        ).catchError((Object _) {}),
      );
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      _session.setForeground(playerVisible(state));

  void _bind() {
    final player = _session.player;
    if (identical(player, _bound)) {
      _refresh();
      return;
    }
    _bound = player;
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    final stream = player.stream;
    _subscriptions.add(
      stream.position.listen((position) {
        final target = _seekTarget;
        if (target != null && (position.inMilliseconds - target).abs() < 1000) {
          _endSeek();
        }
      }),
    );
    _subscriptions.add(
      stream.playing.listen((playing) {
        if (playing) _scheduleHide();
        _refresh();
      }),
    );
    for (final changes in [stream.duration, stream.buffering]) {
      _subscriptions.add(changes.listen((_) => _refresh()));
    }
    _refresh();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  void _endSeek() {
    _seekTimer?.cancel();
    _seekTarget = null;
    _seekValue = null;
  }

  bool get _pinned =>
      _session.paused ||
      !_session.ready ||
      _dragging ||
      _panel != null ||
      _sheets > 0;

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || _pinned || !_visible) return;
      setState(() => _visible = false);
    });
  }

  void _show() {
    if (!_visible) setState(() => _visible = true);
    _scheduleHide();
  }

  void _toggleControls() {
    if (_visible && !_pinned) {
      _hideTimer?.cancel();
      setState(() => _visible = false);
    } else {
      _show();
    }
  }

  void _say(String text) {
    _hintTimer?.cancel();
    setState(() => _hint = text);
    _hintTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _hint = '');
    });
  }

  void _lock() {
    if (_holding) _pressEnd();
    _hideTimer?.cancel();
    _tapTimer?.cancel();
    _streakTimer?.cancel();
    _streak = 0;
    unawaited(HapticFeedback.selectionClick());
    setState(() => _panel = null);
    _session.setLocked(true);
    _say(tr('已锁定，点屏幕显示锁图标'));
  }

  void _unlock() {
    unawaited(HapticFeedback.selectionClick());
    _session.setLocked(false);
    _show();
    _say(tr('已解锁'));
  }

  void _tapUp(TapUpDetails details, double width, bool full) {
    if (_session.locked) {
      _say(tr('已锁定，点屏幕显示锁图标'));
      return;
    }
    final x = details.localPosition.dx;
    // 小屏（竖屏小窗）双击任意位置进横屏全屏，与全屏按钮同路；
    // 全屏里双击仍是中间暂停、两侧快进/快退，不抢。
    final side = !full || !_session.store.playbackPreferences.doubleTapSeek
        ? 0
        : x < width / 4
        ? -1
        : x > width * 3 / 4
        ? 1
        : 0;
    if (_streak != 0) {
      if (side == _streak.sign) return _streakTap(side);
      setState(_commitStreak);
    }
    if (_tapTimer?.isActive ?? false) {
      _tapTimer!.cancel();
      if (!full) {
        final onFullscreen = widget.onFullscreen;
        if (onFullscreen != null) {
          onFullscreen();
        } else {
          _rotate(false);
        }
      } else if (side == 0) {
        _session.togglePlayback();
      } else {
        _startStreak(side);
      }
      return;
    }
    _tapTimer = Timer(const Duration(milliseconds: 300), _toggleControls);
  }

  void _startStreak(int side) {
    final duration = _session.player.state.duration;
    if (!_session.ready || duration <= Duration.zero) return;
    _streak = side;
    _streakTaps = 0;
    unawaited(HapticFeedback.selectionClick());
    _armStreak();
  }

  void _streakTap(int side) {
    _streakTaps++;
    if (_streakTaps.isEven) {
      _streak += side;
      unawaited(HapticFeedback.selectionClick());
    }
    _armStreak();
  }

  void _armStreak() {
    _streakTimer?.cancel();
    _streakTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(_commitStreak);
    });
    setState(() {});
  }

  void _commitStreak() {
    _streakTimer?.cancel();
    final steps = _streak;
    _streak = 0;
    final state = _session.player.state;
    if (steps == 0 || !_session.ready || state.duration <= Duration.zero) {
      return;
    }
    final target = (state.position.inMilliseconds + steps * 10000).clamp(
      0,
      state.duration.inMilliseconds,
    );
    unawaited(_session.seekTo(Duration(milliseconds: target)));
  }

  void _pressStart() {
    if (!_session.ready || _session.locked) return;
    _session.holdBoost();
    unawaited(HapticFeedback.selectionClick());
    setState(() => _holding = true);
  }

  void _pressEnd() {
    if (!_holding) return;
    _session.endBoost();
    setState(() => _holding = false);
  }

  void _rotate(bool full) => unawaited(
    desktopPlatform
        ? setWindowFullScreen(!full)
        : AppDevice.setPlayerOrientation(
            full ? PlayerOrientation.portrait : PlayerOrientation.landscape,
          ),
  );

  void _back(bool full) {
    if (_session.locked) {
      _say(tr('已锁定，点屏幕显示锁图标'));
      return;
    }
    if (_panel != null) {
      setState(() => _panel = null);
      _scheduleHide();
    } else if (full && widget.startFullscreen) {
      unawaited(Navigator.maybePop(context));
    } else if (full) {
      _rotate(true);
    }
  }

  void _openPanel(_Panel panel) {
    _hideTimer?.cancel();
    setState(() => _panel = panel);
  }

  void _closePanel() {
    setState(() => _panel = null);
    _scheduleHide();
  }

  void _saveFailed() {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('播放偏好未能保存，请重试'))));
  }

  Future<void> _change(Future<void> Function() change) async {
    try {
      await change();
    } catch (_) {
      _saveFailed();
    }
  }

  Future<void> _sheet(WidgetBuilder builder, {bool fitContent = false}) async {
    // 连点选集/设置不能叠两个 modal sheet。
    if (_sheets > 0) return;
    _hideTimer?.cancel();
    setState(() => _sheets++);
    try {
      await showPlayerSheet(
        context,
        builder,
        dark: false,
        fitContent: fitContent,
      );
    } finally {
      if (mounted) {
        setState(() {
          _sheets--;
          _visible = true;
        });
        _scheduleHide();
      }
    }
  }

  Future<void> _openSettings() => _sheet(
    (_) => PlaybackSettings(session: _session, onFailure: _saveFailed),
  );

  // 小窗选集与竖屏页同一张 EpisodeSheet（线路/多季/下载选集齐全），
  // 不再只有全屏才有选集入口。
  Future<void> _openEpisodes() => _sheet(
    (_) => EpisodeSheet(
      session: _session,
      canDownload:
          !_session.directPlayback &&
          AppScope.of(context).repository.supportsDownloads &&
          widget.store.canDownload,
      onDownload: (indexes) => unawaited(
        downloadEpisodes(context, widget.store, _session.detail, [
          for (final index in indexes) _session.detail.episodes[index],
        ]),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final full = MediaQuery.orientationOf(context) == Orientation.landscape;
    final theme = Theme.of(context);
    final dark = playerTheme(context);
    final video = Theme(
      data: dark,
      child: Builder(builder: (context) => _video(context, full)),
    );
    return DesktopPlayerShortcuts(
      controller: _inputs,
      repeatSeek: false,
      child: PopScope(
        canPop:
            _panel == null &&
            !_session.locked &&
            (!full || widget.startFullscreen),
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _back(full);
        },
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: full
              ? AppTheme.systemBars(Brightness.dark)
              : AppTheme.systemBars(theme.brightness).copyWith(
                  statusBarIconBrightness: Brightness.light,
                  statusBarBrightness: Brightness.dark,
                ),
          child: full
              ? Scaffold(backgroundColor: Colors.black, body: video)
              : Scaffold(
                  backgroundColor: theme.colorScheme.surface,
                  body: Column(
                    children: [
                      ColoredBox(
                        color: Colors.black,
                        child: SizedBox(
                          width: double.infinity,
                          height: MediaQuery.paddingOf(context).top,
                        ),
                      ),
                      AspectRatio(aspectRatio: 16 / 9, child: video),
                      Expanded(
                        child: RepaintBoundary(child: _details(context)),
                      ),
                    ],
                  ),
                ),
        ),
      ),
    );
  }

  Widget _video(BuildContext context, bool full) {
    return PlayerPointerRegion(
      controller: _inputs,
      enabled: _panel == null,
      child: _videoBody(context, full),
    );
  }

  late final _inputs = PlayerInputController(
    session: () => _session,
    scope: PlayerInputScope.video,
    onHint: _say,
    onFullscreen:
        widget.onFullscreen ??
        () {
          final full =
              MediaQuery.sizeOf(context).width >
              MediaQuery.sizeOf(context).height;
          if (full && widget.startFullscreen) {
            unawaited(Navigator.maybePop(context));
          } else {
            _rotate(full);
          }
        },
  );

  Widget _videoBody(BuildContext context, bool full) {
    final session = _session;
    final locked = session.locked;
    final visible = !locked && (_visible || _pinned);
    final sidePanel = switch (_panel) {
      final panel? when full && _sidePanel(panel) => _panelBody(context, panel),
      _ => null,
    };
    if (sidePanel != null && !_sidePanelShown) _sidePanelMount++;
    _sidePanelShown = sidePanel != null;
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(
          child: PlayerVideo(
            key: ValueKey(session.player),
            handle: widget.handle,
            player: session.player,
            fit: session.videoFit,
            visible: widget.videoVisible,
          ),
        ),
        DanmakuOverlay(
          controller: session.danmaku,
          video: session.videoSize,
          fit: session.videoFit,
          style: session.danmakuStyle,
        ),
        SwipeControls(
          session: session,
          enabled: full && !locked,
          levels: session.store.playbackPreferences.swipeLevels,
          episodes: session.store.playbackPreferences.swipeEpisodes,
          child: LayoutBuilder(
            builder: (context, constraints) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: locked
                  ? null
                  : (details) => _tapUp(details, constraints.maxWidth, full),
              onLongPressStart: locked ? null : (_) => _pressStart(),
              onLongPressEnd: locked ? null : (_) => _pressEnd(),
              onLongPressCancel: locked ? null : _pressEnd,
            ),
          ),
        ),
        FadePresence(
          duration: Motion.medium,
          child: session.ready && session.stalled
              ? const IgnorePointer(
                  child: Center(child: CircularProgressIndicator()),
                )
              : null,
        ),
        FadePresence(
          duration: Motion.medium,
          child: session.loading ? PlaybackLoading(session: session) : null,
        ),
        FadePresence(
          duration: Motion.medium,
          child: switch (session.error) {
            final error? => PlaybackFailure(session: session, error: error),
            null => null,
          },
        ),
        FadePresence(
          scaleFrom: .9,
          child: _streak != 0 ? _streakBadge(full) : null,
        ),
        RepaintBoundary(
          child: IgnorePointer(
            ignoring: !visible,
            child: AnimatedOpacity(
              opacity: visible ? 1 : 0,
              duration: const Duration(milliseconds: 180),
              child: Listener(
                onPointerDown: (_) => _scheduleHide(),
                child: full
                    ? _fullControls(context, visible)
                    : _miniControls(context, visible),
              ),
            ),
          ),
        ),
        if (full && !visible && session.store.playbackPreferences.progressLine)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 2,
            child: RepaintBoundary(
              child: IgnorePointer(child: _thinProgress(context)),
            ),
          ),
        Positioned(
          left: 0,
          right: 0,
          top: full ? 24 : 12,
          child: FadePresence(
            child: session.boosting
                ? IgnorePointer(child: Center(child: _boostBadge()))
                : null,
          ),
        ),
        if (session.saveWarning case final warning?)
          Positioned(
            left: 12,
            right: 12,
            bottom: full ? 120 : 64,
            child: _saveWarning(warning),
          ),
        Positioned.fill(
          child: FadePresence(
            child: switch (_panel) {
              final panel? when full => GestureDetector(
                onTap: _closePanel,
                child: ColoredBox(
                  color: _sidePanel(panel)
                      ? const Color(0x4D000000)
                      : Colors.transparent,
                ),
              ),
              _ => null,
            },
          ),
        ),
        Positioned(
          top: 0,
          right: 0,
          bottom: 0,
          width: 360,
          child: FadePresence(
            // A fresh key on every show keeps reopen-during-fade from reusing
            // the closing panel's state, matching the old unmount behavior.
            key: ValueKey(_sidePanelMount),
            duration: Motion.long,
            slideFrom: const Offset(1, 0),
            child: sidePanel,
          ),
        ),
        if (_panel case final panel? when full)
          if (!_sidePanel(panel))
            Positioned(
              left: 0,
              top: 0,
              child: CompositedTransformFollower(
                link: _links[panel]!,
                showWhenUnlinked: false,
                targetAnchor: Alignment.topCenter,
                followerAnchor: Alignment.bottomCenter,
                offset: const Offset(0, -6),
                child: _popup(context, panel),
              ),
            ),
        FadePresence(
          duration: Motion.medium,
          child: _hint.isEmpty
              ? null
              : IgnorePointer(
                  child: Align(
                    alignment: const Alignment(0, -.5),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: .72),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        _hint,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ),
                ),
        ),
        PlayerLockOverlay(
          locked: locked,
          alignments: const [Alignment.centerLeft],
          padding: EdgeInsets.only(
            left: full
                ? math.max(MediaQuery.viewPaddingOf(context).left, 20)
                : 6,
            right: full
                ? math.max(MediaQuery.viewPaddingOf(context).right, 20)
                : 6,
          ),
          onUnlock: _unlock,
          onBlocked: () => _say(tr('已锁定，点击锁图标解锁')),
        ),
      ],
    );
  }

  bool _sidePanel(_Panel panel) =>
      panel == _Panel.episodes || panel == _Panel.settings;

  Widget _miniControls(BuildContext context, bool visible) {
    final session = _session;
    final padding = MediaQuery.paddingOf(context);
    final left = padding.left + 4;
    final right = padding.right + 4;
    return Stack(
      fit: StackFit.expand,
      children: [
        const IgnorePointer(
          child: Align(
            alignment: Alignment.topCenter,
            child: _Shade(height: 64, top: true),
          ),
        ),
        const IgnorePointer(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: _Shade(height: 96, top: false),
          ),
        ),
        Positioned(
          left: left,
          right: right,
          top: 0,
          height: 56,
          child: Row(
            children: [
              _icon(
                Icons.arrow_back_rounded,
                tr('返回'),
                () => unawaited(Navigator.maybePop(context)),
              ),
              if (PlayerHomeButton.available(context))
                const PlayerHomeButton(size: 44),
              const SizedBox(width: 4),
              // 顶栏与竖屏/全屏同一套：剧名+集号、追剧、小窗、锁定。
              Expanded(child: _titleBlock()),
              FollowIcon(
                store: widget.store,
                drama: session.detail.drama,
                color: Colors.white,
                activeColor: _v3
                    ? V3.switchOn
                    : Theme.of(context).colorScheme.primaryFixedDim,
                size: 22,
                extent: 44,
              ),
              if (widget.onMiniWindow case final onMiniWindow?)
                _icon(
                  Icons.picture_in_picture_alt_rounded,
                  tr('小窗'),
                  onMiniWindow,
                ),
              if (!desktopPlatform)
                PlayerLockButton(locked: false, onPressed: _lock),
            ],
          ),
        ),
        Positioned(
          left: left,
          right: right,
          bottom: 4,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  spacing: 10,
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 24,
                        child: _progress(
                          context,
                          thumb: _v3 ? 9 : 6,
                          active: visible,
                        ),
                      ),
                    ),
                    if (_v3) _clock(13, active: visible),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              SizedBox(
                height: _v3 ? 48 : 44,
                child: Builder(
                  builder: (context) {
                    final leftControls = <Widget>[
                      _playButton(size: 40, iconSize: 26, bare: _v3),
                      _icon(
                        Icons.skip_previous_rounded,
                        tr('上一集'),
                        session.hasPrevious
                            ? () => unawaited(session.previous())
                            : null,
                        size: 40,
                        bare: _v3,
                      ),
                      _icon(
                        Icons.skip_next_rounded,
                        tr('下一集'),
                        session.hasNextOrSeason
                            ? () => unawaited(session.next())
                            : null,
                        size: 40,
                        bare: _v3,
                      ),
                      if (!_v3) _clock(13, active: visible),
                    ];
                    // 右胶囊与竖屏/全屏同序：弹幕·设置·选集·全屏
                    // （倍速/清晰度/投屏/比例在播放设置里，宽度够的全屏
                    // 才直接摆出来；弹幕样式也在播放设置里，不再单放调样式钮）。
                    final rightControls = <Widget>[
                      if (session.danmakuSupported) _danmakuButton(),
                      _icon(
                        Icons.settings_rounded,
                        tr('播放设置'),
                        _openSettings,
                        size: 40,
                        bare: _v3,
                      ),
                      _textButton(
                        tr('选集'),
                        tr('选集'),
                        () => unawaited(_openEpisodes()),
                        bold: true,
                      ),
                      _icon(
                        Icons.fullscreen_rounded,
                        tr('全屏'),
                        widget.onFullscreen ?? () => _rotate(false),
                        size: 40,
                        bare: _v3,
                      ),
                    ];
                    return _v3
                        ? Row(
                            children: [
                              _capsule(leftControls),
                              const Spacer(),
                              _capsule(rightControls),
                            ],
                          )
                        : Row(
                            children: [
                              ...leftControls,
                              const Spacer(),
                              ...rightControls,
                            ],
                          );
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _fullControls(BuildContext context, bool visible) {
    final session = _session;
    final preferences = session.store.playbackPreferences;
    final padding = MediaQuery.viewPaddingOf(context);
    final left = math.max(padding.left, 20.0);
    final right = math.max(padding.right, 20.0);
    final top = math.max(padding.top, 8.0);
    final bottom = math.max(padding.bottom, 8.0);
    final ready = session.ready;
    return Stack(
      fit: StackFit.expand,
      children: [
        const IgnorePointer(
          child: Align(
            alignment: Alignment.topCenter,
            child: _Shade(height: 110, top: true),
          ),
        ),
        const IgnorePointer(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: _Shade(height: 150, top: false),
          ),
        ),
        Positioned(
          left: left,
          right: right,
          top: top,
          height: 56,
          child: Row(
            children: [
              _icon(
                Icons.arrow_back_rounded,
                widget.startFullscreen ? tr('返回') : tr('退出全屏'),
                () => _back(true),
              ),
              if (PlayerHomeButton.available(context))
                const PlayerHomeButton(size: 44),
              const SizedBox(width: 4),
              Expanded(child: _titleBlock()),
              FollowIcon(
                store: widget.store,
                drama: session.detail.drama,
                color: Colors.white,
                activeColor: Theme.of(context).colorScheme.primaryFixedDim,
                size: 22,
                extent: 44,
              ),
              const SizedBox(width: 8),
              if (preferences.showNetworkSpeed) ...[
                NetworkSpeedText(
                  session: session,
                  active: visible,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: .78),
                    fontSize: 12,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(width: 12),
              ],
              _FullSystemStatus(
                active: visible,
                showClock: preferences.showClock,
              ),
              const SizedBox(width: 4),
              // 弹幕/设置/选集统一在底胶囊，顶栏右侧只留小窗与锁定，
              // 与竖屏/小窗顶栏同序。
              if (widget.onMiniWindow case final onMiniWindow?)
                _icon(
                  Icons.picture_in_picture_alt_rounded,
                  tr('小窗'),
                  onMiniWindow,
                ),
              if (!desktopPlatform)
                PlayerLockButton(locked: false, onPressed: _lock),
            ],
          ),
        ),
        if (session.detail.seasons.length > 1)
          Positioned(
            key: const ValueKey('seasons'),
            left: left + 8,
            right: right + 8,
            bottom: bottom + (_v3 ? 92 : 86),
            height: 36,
            child: PlayerSeasonStrip(
              session: session,
              onInteract: _show,
              onFailure: _say,
            ),
          ),
        Positioned(
          left: left + 8,
          right: right + 8,
          bottom: bottom + (_v3 ? 58 : 52),
          height: 28,
          child: _progress(context, thumb: _v3 ? 9 : 8, active: visible),
        ),
        Positioned(
          left: left,
          right: right,
          bottom: bottom,
          height: 48,
          child: Builder(
            builder: (context) {
              // 双玻璃胶囊：左播放控制，右倍速/清晰度/弹幕/设置/选集/投屏/比例；
              // 每个按钮都接真实功能（切集、面板、投屏）。
              final leftControls = <Widget>[
                _playButton(size: 40, iconSize: 28, bare: _v3),
                _icon(
                  Icons.skip_previous_rounded,
                  tr('上一集'),
                  session.hasPrevious
                      ? () => unawaited(session.previous())
                      : null,
                  size: 40,
                  iconSize: 26,
                  bare: _v3,
                ),
                _icon(
                  Icons.skip_next_rounded,
                  tr('下一集'),
                  session.hasNextOrSeason
                      ? () => unawaited(session.next())
                      : null,
                  size: 40,
                  iconSize: 26,
                  bare: _v3,
                ),
                const SizedBox(width: 6),
                _clock(13, active: visible),
                const SizedBox(width: 8),
              ];
              final rightControls = <Widget>[
                CompositedTransformTarget(
                  link: _links[_Panel.speed]!,
                  child: _textButton(
                    speedLabel(session.speed),
                    tr('倍速'),
                    ready ? () => _openPanel(_Panel.speed) : null,
                    bold: true,
                  ),
                ),
                CompositedTransformTarget(
                  link: _links[_Panel.quality]!,
                  child: _textButton(
                    session.qualityLabel,
                    tr('清晰度'),
                    ready && !session.local
                        ? () => _openPanel(_Panel.quality)
                        : null,
                  ),
                ),
                if (session.danmakuSupported) _danmakuButton(),
                _icon(
                  Icons.settings_rounded,
                  tr('播放设置'),
                  () => _openPanel(_Panel.settings),
                  size: 40,
                  bare: _v3,
                ),
                _textButton(
                  tr('选集'),
                  tr('选集'),
                  () => _openPanel(_Panel.episodes),
                  bold: true,
                ),
                if (_v3 && castSupported)
                  _icon(
                    Icons.cast_rounded,
                    tr('投屏'),
                    () => unawaited(startCast(context, session)),
                    size: 40,
                    bare: true,
                  ),
                CompositedTransformTarget(
                  link: _links[_Panel.fit]!,
                  child: _icon(
                    Icons.aspect_ratio_rounded,
                    tr('画面比例 · {0}', [session.videoFit.label]),
                    () => _openPanel(_Panel.fit),
                    size: 40,
                    color: session.videoFit == VideoFit.auto
                        ? null
                        : _v3
                        ? V3.switchOn
                        : Theme.of(context).colorScheme.primary,
                    bare: _v3,
                  ),
                ),
                // 退出全屏只在顶栏返回键，底胶囊不重复。
              ];
              return Row(
                children: [
                  if (_v3) _capsule(leftControls) else ...leftControls,
                  const Spacer(),
                  if (_v3) _capsule(rightControls) else ...rightControls,
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  bool get _v3 => widget.store.v3Ui;

  Widget _capsule(List<Widget> children) =>
      PlayerGlassCapsule(children: children);

  /// 顶栏剧名+集号，三处同一字号/阴影。
  Widget _titleBlock() {
    const shadow = [Shadow(color: Color(0x66000000), blurRadius: 2)];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _session.detail.drama.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 16,
            fontWeight: FontWeight.w700,
            shadows: shadow,
          ),
        ),
        Text(
          _session.episode.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: Colors.white.withValues(alpha: .78),
            fontSize: 12,
            shadows: shadow,
          ),
        ),
      ],
    );
  }

  Widget _playButton({
    required double size,
    required double iconSize,
    bool bare = false,
  }) {
    final playing = !_session.paused;
    return _icon(
      playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
      playing ? tr('暂停') : tr('播放'),
      _session.ready ? _session.togglePlayback : null,
      size: size,
      iconSize: iconSize,
      animated: true,
      bare: bare,
    );
  }

  Widget _clock(double fontSize, {required bool active}) =>
      PlaybackProgressBuilder(
        player: _session.player,
        active: active,
        listenBuffer: false,
        builder: (context) {
          if (_session.live) {
            return Text(
              tr('直播中'),
              maxLines: 1,
              style: TextStyle(
                fontSize: fontSize,
                color: Colors.white.withValues(alpha: .86),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            );
          }
          final state = _session.player.state;
          final position = _seekValue != null
              ? Duration(milliseconds: _seekValue!.round())
              : state.position;
          return Text(
            '${formatClock(position)} / ${formatClock(state.duration)}',
            maxLines: 1,
            style: TextStyle(
              fontSize: fontSize,
              color: Colors.white.withValues(alpha: .86),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          );
        },
      );

  Widget _danmakuButton() => PlayerDanmakuButton(
    enabled: _session.danmakuEnabled,
    v3: _v3,
    onPressed: () => _change(_session.toggleDanmaku),
  );

  Widget _icon(
    IconData icon,
    String label,
    VoidCallback? onPressed, {
    double size = 44,
    double iconSize = 24,
    Color? color,
    bool animated = false,
    bool bare = false,
  }) => PlayerControlIcon(
    icon: icon,
    label: label,
    onPressed: onPressed,
    size: size,
    iconSize: iconSize,
    color: color,
    animated: animated,
    // 胶囊外（顶栏）用黑色圆形钮，胶囊内裸图标。
    circled: _v3 && !bare,
  );

  Widget _textButton(
    String text,
    String label,
    VoidCallback? onPressed, {
    bool bold = false,
  }) => PlayerControlText(
    text: text,
    label: label,
    onPressed: onPressed,
    bold: bold,
  );

  Widget _progress(
    BuildContext context, {
    required double thumb,
    required bool active,
  }) => RepaintBoundary(
    child: PlaybackProgressBuilder(
      player: _session.player,
      active: active,
      builder: (context) => _progressBar(context, thumb: thumb),
    ),
  );

  Widget _progressBar(BuildContext context, {required double thumb}) {
    final session = _session;
    if (session.live) return const SizedBox.shrink();
    final state = session.player.state;
    final duration = state.duration;
    final seekable = session.ready && duration > Duration.zero;
    final max = duration.inMilliseconds > 0
        ? duration.inMilliseconds.toDouble()
        : 1.0;
    final position = (_seekValue ?? state.position.inMilliseconds.toDouble())
        .clamp(0.0, max);
    final colors = Theme.of(context).colorScheme;
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: 3,
        padding: EdgeInsets.zero,
        activeTrackColor: _v3 ? V3.pillWhite : colors.primary,
        thumbColor: _v3 ? V3.pillWhite : colors.primary,
        inactiveTrackColor: Colors.white.withValues(alpha: .25),
        secondaryActiveTrackColor: Colors.white.withValues(alpha: .4),
        thumbShape: RoundSliderThumbShape(enabledThumbRadius: thumb),
        overlayShape: SliderComponentShape.noOverlay,
        trackShape: const RoundedRectSliderTrackShape(),
      ),
      child: ContainedSlider(
        slider: Slider(
          value: position,
          max: max,
          secondaryTrackValue: state.buffer.inMilliseconds.toDouble().clamp(
            0.0,
            max,
          ),
          semanticFormatterCallback: (value) =>
              formatClock(Duration(milliseconds: value.round())),
          onChangeStart: seekable
              ? (value) {
                  _seekTimer?.cancel();
                  _seekTarget = null;
                  _hideTimer?.cancel();
                  setState(() {
                    _dragging = true;
                    _seekValue = value;
                  });
                }
              : null,
          onChanged: seekable
              ? (value) => setState(() => _seekValue = value)
              : null,
          onChangeEnd: (value) {
            _dragging = false;
            if (seekable) {
              _seekTarget = value;
              _seekTimer?.cancel();
              _seekTimer = Timer(const Duration(seconds: 2), () {
                if (mounted) setState(_endSeek);
              });
              unawaited(session.seekTo(Duration(milliseconds: value.round())));
              setState(() {});
            } else {
              setState(_endSeek);
            }
            _scheduleHide();
          },
        ),
      ),
    );
  }

  Widget _thinProgress(BuildContext context) => PlaybackProgressBuilder(
    player: _session.player,
    listenBuffer: false,
    minInterval: const Duration(seconds: 1),
    builder: (context) {
      if (_session.live) return const SizedBox.shrink();
      final state = _session.player.state;
      final duration = state.duration.inMilliseconds;
      return LinearProgressIndicator(
        value: duration > 0 ? state.position.inMilliseconds / duration : 0,
        minHeight: 2,
        color: _v3 ? V3.pillWhite : Theme.of(context).colorScheme.primary,
        backgroundColor: Colors.white.withValues(alpha: .2),
      );
    },
  );

  Widget _streakBadge(bool full) {
    final forward = _streak > 0;
    return IgnorePointer(
      child: Align(
        alignment: Alignment(forward ? .75 : -.75, 0),
        child: Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: .5),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: [
              Icon(
                forward
                    ? Icons.fast_forward_rounded
                    : Icons.fast_rewind_rounded,
                size: 20,
                color: Colors.white,
              ),
              Text(
                tr('{0} {1} 秒', [
                  forward ? tr('快进') : tr('快退'),
                  _streak.abs() * 10,
                ]),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _boostBadge() => Container(
    height: 32,
    padding: const EdgeInsets.symmetric(horizontal: 14),
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: .5),
      borderRadius: BorderRadius.circular(16),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        const Icon(Icons.fast_forward_rounded, size: 16, color: Colors.white),
        Text(
          tr('{0}播放中', [_session.store.playbackPreferences.boostLabel]),
          style: const TextStyle(
            color: Colors.white,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );

  Widget _saveWarning(String warning) => Material(
    color: const Color(0xE6322424),
    borderRadius: BorderRadius.circular(10),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              warning,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
          TextButton(onPressed: _session.saveProgress, child: Text(tr('重试保存'))),
        ],
      ),
    ),
  );

  Widget _panelBody(BuildContext context, _Panel panel) {
    final colors = Theme.of(context).colorScheme;
    final right = MediaQuery.viewPaddingOf(context).right;
    final session = _session;
    final episodes = panel == _Panel.episodes;
    return Material(
      color: _v3
          ? V3.bgCard.withValues(alpha: .94)
          : colors.surfaceContainerLow.withValues(alpha: .94),
      child: Padding(
        padding: EdgeInsets.only(right: right, top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetHeader(
              children: [
                Text(
                  panel == _Panel.episodes ? tr('选集') : tr('播放设置'),
                  style: sheetTitle,
                ),
                Expanded(
                  child: Text(
                    episodes
                        ? tr('共 {0} 集', [session.detail.episodes.length])
                        : '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: _closePanel,
                  icon: const Icon(Icons.close_rounded),
                  tooltip: tr('关闭'),
                ),
              ],
            ),
            if (episodes && session.detail.seasons.length > 1)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    spacing: 8,
                    children: [
                      for (final season in session.detail.seasons)
                        ChoiceChip(
                          label: Text(
                            season.upcoming
                                ? tr('{0} · 待上线', [season.label])
                                : season.label,
                          ),
                          selected: season.drama.id == session.detail.drama.id,
                          showCheckmark: false,
                          onSelected:
                              season.upcoming ||
                                  session.switchingSeason ||
                                  season.drama.id == session.detail.drama.id
                              ? null
                              : (_) => unawaited(
                                  session.playSeason(season).then((ok) {
                                    // 与竖屏/音频页一致：换季失败要出声，
                                    // 不能点了没反应像按钮坏了。
                                    if (!ok && mounted) {
                                      _say(tr('{0}切换失败，请稍后重试', [season.label]));
                                    }
                                  }),
                                ),
                        ),
                    ],
                  ),
                ),
              ),
            if (episodes && session.detail.playLines.length > 1)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                child: _LineChips(
                  lines: session.detail.playLines,
                  currentId: session.detail.lineId,
                  onSelected: session.switchLine,
                ),
              ),
            Expanded(
              child: episodes
                  ? EpisodeGrid(
                      episodes: session.detail.episodes,
                      current: session.index,
                      selecting: false,
                      selected: const {},
                      touch: true,
                      onSelectionChanged: () {},
                      onPick: (index) {
                        _closePanel();
                        if (index != session.index) {
                          unawaited(session.play(index));
                        }
                      },
                    )
                  : PlaybackSettingsList(
                      session: session,
                      onFailure: _saveFailed,
                      // 小窗/投屏已在全屏表面（顶栏/底胶囊，v3），
                      // 设置表不重复；非 v3 表面无投屏钮，保留唯一入口。
                      showMiniWindow: false,
                      showCast: !_v3,
                      onCast: () {
                        _closePanel();
                        unawaited(startCast(context, session));
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _popup(BuildContext context, _Panel panel) {
    final session = _session;
    return Material(
      color: _v3 ? V3.bgCard.withValues(alpha: .95) : const Color(0xE0141414),
      borderRadius: BorderRadius.circular(_v3 ? V3.radiusCard : 12),
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: switch (panel) {
          _Panel.speed => SizedBox(
            width: 260,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _options<double>(
                  values: playbackSpeeds.reversed.toList(),
                  selected: session.speed,
                  label: speedLabel,
                  onSelected: (value) => _change(() => session.setSpeed(value)),
                ),
                CustomSpeedSlider(
                  speed: session.speed,
                  dark: true,
                  onSelected: (speed) => _change(() => session.setSpeed(speed)),
                ),
              ],
            ),
          ),
          _Panel.fit => _options<VideoFit>(
            values: VideoFit.values,
            selected: session.videoFit,
            label: (value) => value.label,
            onSelected: (value) => _change(() => session.setVideoFit(value)),
          ),
          _ => _options<int>(
            values: [...session.qualities, 0],
            selected: session.quality,
            label: (value) => value == 0 ? tr('自动') : '${value}P',
            onSelected: (value) => _change(() => session.setQuality(value)),
          ),
        },
      ),
    );
  }

  Widget _options<T>({
    required List<T> values,
    required T selected,
    required String Function(T) label,
    required void Function(T) onSelected,
  }) {
    final colors = Theme.of(context).colorScheme;
    return IntrinsicWidth(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final value in values)
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                _closePanel();
                onSelected(value);
              },
              child: Container(
                height: 36,
                constraints: const BoxConstraints(minWidth: 72),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                decoration: _v3 && value == selected
                    ? const BoxDecoration(
                        color: V3.pillWhite,
                        borderRadius: BorderRadius.all(Radius.circular(999)),
                      )
                    : null,
                child: Text(
                  label(value),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: value == selected
                        ? FontWeight.w600
                        : FontWeight.w600,
                    color: value == selected
                        ? _v3
                              ? V3.onPillWhite
                              : colors.primary
                        : Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // 播放页下方只留简介：选集入口在小窗/全屏控制里，
  // 下方不再重复一份。
  Widget _details(BuildContext context) =>
      SafeArea(top: false, child: _intro(context));

  Widget _intro(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final session = _session;
    final drama = session.detail.drama;
    final meta = _v3
        ? [
            if (drama.category.isNotEmpty) drama.category,
            tr('全 {0} 集', [session.detail.episodes.length]),
            if (drama.releaseLabel != tr('状态未知')) drama.releaseLabel,
            SourceSite.byId(drama.source).name,
          ]
        : [
            SourceSite.byId(drama.source).name,
            tr('共 {0} 集', [session.detail.episodes.length]),
            if (drama.releaseLabel != tr('状态未知')) drama.releaseLabel,
            if (drama.category.isNotEmpty) drama.category,
          ];
    final description = drama.description.trim();
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  drama.title,
                  style: const TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ),
            Transform.translate(
              offset: const Offset(8, 0),
              child: FollowIcon(
                store: widget.store,
                drama: drama,
                color: colors.onSurfaceVariant,
                activeColor: _v3 ? V3.switchOn : colors.primary,
                extent: 44,
              ),
            ),
          ],
        ),
        Text(
          meta.join(' · '),
          style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
        ),
        const SizedBox(height: 10),
        Text(
          description.isEmpty ? tr('暂无简介') : description,
          style: TextStyle(
            fontSize: 14,
            height: 1.6,
            color: description.isEmpty
                ? colors.onSurfaceVariant
                : colors.onSurface,
          ),
        ),
      ],
    );
  }
}

String _two(int value) => value.toString().padLeft(2, '0');

class _FullSystemStatus extends StatefulWidget {
  const _FullSystemStatus({required this.active, required this.showClock});
  final bool active;
  final bool showClock;

  @override
  State<_FullSystemStatus> createState() => _FullSystemStatusState();
}

class _FullSystemStatusState extends State<_FullSystemStatus> {
  static const _interval = Duration(seconds: 20);
  Timer? _clockTimer;
  DateTime _now = DateTime.now();
  DateTime? _lastBatteryAt;
  bool _batteryLoading = false;
  ({int level, bool charging})? _battery;

  @override
  void initState() {
    super.initState();
    _sync(fromLifecycle: true);
  }

  @override
  void didUpdateWidget(_FullSystemStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) {
      _sync(fromLifecycle: true);
    }
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    super.dispose();
  }

  void _sync({required bool fromLifecycle}) {
    if (!widget.active) {
      _clockTimer?.cancel();
      _clockTimer = null;
      return;
    }
    _tick(notify: !fromLifecycle);
    _clockTimer ??= Timer.periodic(_interval, (_) => _tick(notify: true));
  }

  void _tick({required bool notify}) {
    final now = DateTime.now();
    if (now.hour != _now.hour || now.minute != _now.minute) {
      if (notify && mounted) {
        setState(() => _now = now);
      } else {
        _now = now;
      }
    }
    if (!_batteryLoading &&
        (_lastBatteryAt == null ||
            now.difference(_lastBatteryAt!) >= _interval)) {
      _lastBatteryAt = now;
      _batteryLoading = true;
      unawaited(_pollBattery());
    }
  }

  Future<void> _pollBattery() async {
    try {
      final battery = await AppDevice.battery();
      if (!mounted) return;
      if (battery != _battery) {
        if (widget.active) {
          setState(() => _battery = battery);
        } else {
          _battery = battery;
        }
      }
    } finally {
      _batteryLoading = false;
    }
  }

  Widget _batteryMark(({int level, bool charging}) battery) {
    const levels = [
      Icons.battery_0_bar_rounded,
      Icons.battery_1_bar_rounded,
      Icons.battery_2_bar_rounded,
      Icons.battery_3_bar_rounded,
      Icons.battery_4_bar_rounded,
      Icons.battery_5_bar_rounded,
      Icons.battery_6_bar_rounded,
      Icons.battery_full_rounded,
    ];
    final level = battery.level.clamp(0, 100);
    return Semantics(
      label: tr('电量 {0}%', [level]),
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 2,
        children: [
          Icon(
            battery.charging
                ? Icons.battery_charging_full_rounded
                : levels[(level * 7 / 100).round()],
            size: 18,
            color: Colors.white,
          ),
          Text(
            '$level%',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final battery = _battery;
    if (battery == null && !widget.showClock) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (battery != null) ...[
          _batteryMark(battery),
          const SizedBox(width: 12),
        ],
        if (widget.showClock)
          Text(
            '${_two(_now.hour)}:${_two(_now.minute)}',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
      ],
    );
  }
}

class _Shade extends StatelessWidget {
  const _Shade({required this.height, required this.top});
  final double height;
  final bool top;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    height: height,
    child: DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: top ? Alignment.topCenter : Alignment.bottomCenter,
          end: top ? Alignment.bottomCenter : Alignment.topCenter,
          colors: const [Color(0x99000000), Color(0x00000000)],
        ),
      ),
    ),
  );
}

/// 多线路 chips（选集面板内）：选中白底黑字，未选玻璃胶囊，
/// 点选真实切换播放线路。
class _LineChips extends StatelessWidget {
  const _LineChips({
    required this.lines,
    required this.currentId,
    required this.onSelected,
  });
  final List<PlayLine> lines;
  final String currentId;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Text(
        tr('线路'),
        style: const TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: V3.textSecondary,
        ),
      ),
      const SizedBox(width: V3.chipGap),
      Expanded(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            spacing: V3.chipGap,
            children: [
              for (final line in lines)
                Material(
                  color: line.id == currentId ? V3.pillWhite : V3.glassCard,
                  shape: StadiumBorder(
                    side: BorderSide(
                      color: line.id == currentId
                          ? Colors.transparent
                          : V3.glassCardBorder,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => onSelected(line.id),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: V3.chipPaddingH,
                        vertical: V3.chipPaddingV,
                      ),
                      child: Text(
                        line.name,
                        style: TextStyle(
                          fontSize: V3.fontChip,
                          fontWeight: line.id == currentId
                              ? FontWeight.w600
                              : FontWeight.w600,
                          color: line.id == currentId
                              ? V3.onPillWhite
                              : V3.textPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ],
  );
}
