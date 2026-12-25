import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../android_exo_player.dart';
import '../../app_language.dart';
import '../../media_controls.dart';
import '../../playback_preferences.dart';
import '../../playback_session.dart';
import '../../source_account.dart';
import '../app_scope.dart';
import '../settings/login_verify_view.dart';
import '../shell/app_shell.dart';
import '../settings/source_account_view.dart';
import '../theme/motion.dart';
import '../widgets/contained_slider.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/play_line_chips.dart';
import 'cast_page.dart';
import 'custom_speed_slider.dart';
import 'danmaku_overlay.dart';
import 'episode_grid.dart';
import 'fade_presence.dart';
import 'playback_handle.dart';
import 'playback_sheets.dart';
import 'player_lock.dart';
import 'player_season_strip.dart';
import 'player_status.dart';
import 'player_video.dart';
import 'swipe_controls.dart';

String formatClock(Duration value) {
  final seconds = value.inSeconds;
  String two(int number) => number.toString().padLeft(2, '0');
  final clock = '${two(seconds ~/ 60 % 60)}:${two(seconds % 60)}';
  return seconds >= 3600 ? '${seconds ~/ 3600}:$clock' : clock;
}

enum _Popup { quality, speed, fit, sleep, volume }

class PlayerSurface extends StatefulWidget {
  const PlayerSurface({
    super.key,
    required this.handle,
    required this.hint,
    this.touch = false,
    required this.fullscreen,
    required this.wide,
    required this.onFullscreen,
    this.onWide,
    this.onWheel,
    this.onPointerDown,
    this.onMiniWindow,
    this.episodesButton = true,
    required this.onSurface,
    required this.onSay,
    this.videoVisible = true,
  });
  final PlaybackHandle handle;
  final ValueListenable<String> hint;
  final bool touch;
  final bool fullscreen;
  final bool wide;
  final VoidCallback onFullscreen;
  final VoidCallback? onWide;
  final bool Function(PointerSignalEvent)? onWheel;
  final bool Function(PointerDownEvent)? onPointerDown;
  final VoidCallback? onMiniWindow;

  /// 外层已有常驻选集侧栏时关掉工具栏选集键，避免同屏两个选集入口。
  final bool episodesButton;
  final VoidCallback onSurface;
  final ValueChanged<String> onSay;
  final bool videoVisible;

  @override
  State<PlayerSurface> createState() => _PlayerSurfaceState();
}

class _PlayerSurfaceState extends State<PlayerSurface> {
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  final _links = {for (final popup in _Popup.values) popup: LayerLink()};
  Timer? _hideTimer;
  Timer? _pointerTimer;
  Timer? _closeTimer;
  Timer? _tapTimer;
  Timer? _streakTimer;
  int? _primaryPointer;
  Offset? _primaryDown;
  int? _secondaryPointer;
  Offset? _secondaryDown;
  Offset? _lastDesktopTap;
  int _streak = 0;
  int _streakTaps = 0;
  bool _holding = false;
  bool _visible = true;
  bool _episodesOpen = false;
  bool _overBar = false;
  bool _pointer = false;
  _Popup? _popup;
  double? _seekValue;
  double? _seekTarget;
  Timer? _seekTimer;
  Player? _bound;
  final _textWidthCache = <(String, bool, TextScaler), double>{};

  PlaybackSession get _session => widget.handle.session;

  String get _engineBadge => switch (_session.activeEngineLabel) {
    'avplayer' => 'AVPlayer',
    'exoplayer' => 'Exo',
    _ => 'mpv',
  };

  void _endSeek() {
    _seekTimer?.cancel();
    _seekTarget = null;
    _seekValue = null;
  }

  @override
  void initState() {
    super.initState();
    _session.addListener(_bind);
    _bind();
  }

  void _bind() {
    final player = _session.player;
    if (identical(player, _bound)) return;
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
          _refresh();
        }
      }),
    );
    for (final changes in [stream.duration, stream.buffering, stream.volume]) {
      _subscriptions.add(changes.listen((_) => _refresh()));
    }
    _subscriptions.add(
      stream.playing.listen((playing) {
        if (playing) _scheduleHide();
        _refresh();
      }),
    );
  }

  @override
  void dispose() {
    _session.removeListener(_bind);
    _hideTimer?.cancel();
    _pointerTimer?.cancel();
    _closeTimer?.cancel();
    _seekTimer?.cancel();
    _tapTimer?.cancel();
    _streakTimer?.cancel();
    if (_holding) _session.endBoost();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  bool get _controlsVisible =>
      !_session.locked &&
      (_visible ||
          _episodesOpen ||
          _session.paused ||
          _session.stalled ||
          !_session.ready);

  bool get _lockable => widget.touch && widget.fullscreen && !desktopPlatform;

  void _lock() {
    _pressEnd();
    _tapTimer?.cancel();
    _hideTimer?.cancel();
    if (_streak != 0) setState(_commitStreak);
    _close();
    unawaited(HapticFeedback.selectionClick());
    _session.setLocked(true);
    widget.onSay(tr('已锁定，点屏幕显示锁图标'));
  }

  void _unlock() {
    unawaited(HapticFeedback.selectionClick());
    _session.setLocked(false);
    _show();
    widget.onSay(tr('已解锁'));
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(Duration(milliseconds: widget.touch ? 3000 : 500), () {
      final state = _session.player.state;
      if (!mounted ||
          _overBar ||
          _episodesOpen ||
          _popup != null ||
          _seekValue != null ||
          !state.playing ||
          state.buffering ||
          _session.boosting) {
        return;
      }
      setState(() => _visible = false);
    });
  }

  void _movePointer() {
    if (!_pointer) setState(() => _pointer = true);
    _pointerTimer?.cancel();
    _pointerTimer = Timer(const Duration(seconds: 1), () {
      if (mounted) setState(() => _pointer = false);
    });
  }

  void _show() {
    if (!mounted) return;
    if (!_visible) setState(() => _visible = true);
    _scheduleHide();
  }

  void _open(_Popup popup) {
    _closeTimer?.cancel();
    if (_popup != popup) setState(() => _popup = popup);
    _show();
  }

  void _closeLater() {
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 200), _close);
  }

  void _close() {
    _closeTimer?.cancel();
    if (!mounted || _popup == null) return;
    setState(() => _popup = null);
    _scheduleHide();
  }

  void _toggleControls() {
    if (_visible && !_session.paused && _session.ready && !_session.stalled) {
      _hideTimer?.cancel();
      setState(() => _visible = false);
    } else {
      _show();
    }
  }

  void _tapUp(TapUpDetails details, double width) {
    widget.onSurface();
    final x = details.localPosition.dx;
    // 小屏（未全屏）双击任意位置进全屏，与全屏按钮同路；
    // 全屏里双击仍是中间暂停、两侧快进/快退，不抢。
    final side =
        !widget.fullscreen || !_session.store.playbackPreferences.doubleTapSeek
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
      if (!widget.fullscreen) {
        widget.onFullscreen();
      } else if (side == 0) {
        _session.togglePlayback();
      } else {
        _startStreak(side);
      }
      return;
    }
    _tapTimer = Timer(const Duration(milliseconds: 300), _toggleControls);
  }

  void _wheel(PointerSignalEvent event) {
    if (_overBar || _popup != null) return;
    widget.onWheel?.call(event);
  }

  void _pointerDown(PointerDownEvent event) {
    if (_overBar || _popup != null) return;
    widget.onPointerDown?.call(event);
  }

  void _desktopPointerDown(PointerDownEvent event) {
    _pointerDown(event);
    if (event.buttons == kPrimaryMouseButton) {
      _primaryPointer = event.pointer;
      _primaryDown = event.position;
    } else if (event.buttons == kSecondaryMouseButton) {
      _secondaryPointer = event.pointer;
      _secondaryDown = event.position;
    }
  }

  void _desktopPointerMove(PointerMoveEvent event) {
    if (event.pointer == _primaryPointer &&
        _primaryDown != null &&
        (event.position - _primaryDown!).distance > kTouchSlop) {
      _primaryPointer = null;
      _primaryDown = null;
    }
    if (event.pointer == _secondaryPointer &&
        _secondaryDown != null &&
        (event.position - _secondaryDown!).distance > kTouchSlop) {
      _secondaryPointer = null;
      _secondaryDown = null;
    }
  }

  void _desktopPointerUp(PointerUpEvent event) {
    if (event.pointer == _primaryPointer) {
      final down = _primaryDown;
      _primaryPointer = null;
      _primaryDown = null;
      if (down == null || (event.position - down).distance > kTouchSlop) {
        return;
      }
      if ((_tapTimer?.isActive ?? false) &&
          _lastDesktopTap != null &&
          (event.position - _lastDesktopTap!).distance <= kDoubleTapSlop) {
        _tapTimer!.cancel();
        _lastDesktopTap = null;
        widget.onFullscreen();
        return;
      }
      _lastDesktopTap = event.position;
      _tapTimer?.cancel();
      _tapTimer = Timer(kDoubleTapTimeout, () {
        _lastDesktopTap = null;
        if (!mounted) return;
        widget.onSurface();
        _session.togglePlayback();
      });
      return;
    }
    if (event.pointer == _secondaryPointer) {
      final down = _secondaryDown;
      _secondaryPointer = null;
      _secondaryDown = null;
      if (down == null ||
          widget.fullscreen ||
          (event.position - down).distance > kTouchSlop) {
        return;
      }
      widget.onWide?.call();
    }
  }

  void _desktopPointerCancel(PointerCancelEvent event) {
    if (event.pointer == _primaryPointer) {
      _primaryPointer = null;
      _primaryDown = null;
    }
    if (event.pointer == _secondaryPointer) {
      _secondaryPointer = null;
      _secondaryDown = null;
    }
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
    if (!_session.ready) return;
    _session.holdBoost();
    unawaited(HapticFeedback.selectionClick());
    _holding = true;
  }

  void _pressEnd() {
    if (!_holding) return;
    _holding = false;
    _session.endBoost();
  }

  void _saveFailed() {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('播放偏好未能保存，请重试'))));
  }

  Future<void> _change(Future<void> Function() change) async {
    _close();
    widget.onSurface();
    try {
      await change();
    } catch (_) {
      _saveFailed();
    }
  }

  Future<void> _openDanmakuSettings() async {
    _close();
    _hideTimer?.cancel();
    _overBar = false;
    await showDanmakuSettingsDrawer(
      context,
      session: _session,
      onFailure: _saveFailed,
    );
    if (!mounted) return;
    widget.onSurface();
    _scheduleHide();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _session,
    builder: (context, _) {
      final state = _session.player.state;
      final locked = _session.locked;
      final visible = _controlsVisible;
      final popup = visible ? _popup : null;
      return _EmbeddedSwipeSeek(
        session: _session,
        enabled: !locked &&
            (defaultTargetPlatform == TargetPlatform.iOS ||
                defaultTargetPlatform == TargetPlatform.android),
        child: MouseRegion(
        onHover: (_) => _movePointer(),
        cursor: visible || _pointer
            ? MouseCursor.defer
            : SystemMouseCursors.none,
        child: Stack(
          fit: StackFit.expand,
          children: [
            RepaintBoundary(
              child: PlayerVideo(
                key: ValueKey(_session.player),
                handle: widget.handle,
                player: _session.player,
                fit: _session.videoFit,
                visible: widget.videoVisible,
              ),
            ),
            DanmakuOverlay(
              controller: _session.danmaku,
              video: _session.videoSize,
              fit: _session.videoFit,
              style: _session.danmakuStyle,
            ),
            if (widget.touch)
              Listener(
                behavior: HitTestBehavior.translucent,
                onPointerSignal: _wheel,
                onPointerDown: _pointerDown,
                child: SwipeControls(
                  session: _session,
                  enabled: widget.fullscreen && !locked,
                  levels: _session.store.playbackPreferences.swipeLevels,
                  episodes: _session.store.playbackPreferences.swipeEpisodes,
                  child: LayoutBuilder(
                    builder: (context, constraints) => GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: locked
                          ? null
                          : (details) => _tapUp(details, constraints.maxWidth),
                      onLongPressStart: locked ? null : (_) => _pressStart(),
                      onLongPressEnd: locked ? null : (_) => _pressEnd(),
                      onLongPressCancel: locked ? null : _pressEnd,
                    ),
                  ),
                ),
              )
            else
              Listener(
                behavior: HitTestBehavior.opaque,
                onPointerSignal: _wheel,
                onPointerDown: _desktopPointerDown,
                onPointerMove: _desktopPointerMove,
                onPointerUp: _desktopPointerUp,
                onPointerCancel: _desktopPointerCancel,
              ),
            FadePresence(
              duration: Motion.medium,
              child: _session.ready && _session.stalled
                  ? const IgnorePointer(
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : null,
            ),
            FadePresence(
              duration: Motion.medium,
              child: _session.loading
                  ? PlaybackLoading(session: _session)
                  : null,
            ),
            FadePresence(
              duration: Motion.medium,
              child: switch (_session.error) {
                final error? => PlaybackFailure(
                  session: _session,
                  error: error,
                ),
                null => null,
              },
            ),
            _pausedMark(_session.ready && _session.paused),
            FadePresence(
              scaleFrom: .9,
              child: _streak != 0 ? _streakBadge() : null,
            ),
            RepaintBoundary(
              child: IgnorePointer(
                ignoring: !visible,
                child: ExcludeFocus(
                  excluding: !visible,
                  child: AnimatedOpacity(
                    opacity: visible ? 1 : 0,
                    duration: state.playing
                        ? const Duration(milliseconds: 180)
                        : Duration.zero,
                    child: Listener(
                      onPointerDown: widget.touch
                          ? (_) => _scheduleHide()
                          : null,
                      child: _controls(context, visible),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: 80,
              child: MouseRegion(
                hitTestBehavior: HitTestBehavior.translucent,
                onEnter: (_) => _overBar = true,
                onHover: (_) => _show(),
                onExit: (_) {
                  _overBar = false;
                  _scheduleHide();
                },
              ),
            ),
            if (_episodesOpen) ...[
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggleEpisodes,
                ),
              ),
              _episodesPanel(context),
            ],
            if (popup != null && widget.touch)
              GestureDetector(behavior: HitTestBehavior.opaque, onTap: _close),
            if (popup != null)
              Positioned(
                left: 0,
                top: 0,
                child: CompositedTransformFollower(
                  link: _links[popup]!,
                  showWhenUnlinked: false,
                  targetAnchor: Alignment.topCenter,
                  followerAnchor: Alignment.bottomCenter,
                  offset: const Offset(0, -6),
                  child: MouseRegion(
                    onEnter: (_) => _closeTimer?.cancel(),
                    onExit: (_) => _closeLater(),
                    child: _PopupEnter(
                      key: ValueKey(popup),
                      child: _popupBody(context, popup),
                    ),
                  ),
                ),
              ),
            _hint(),
            if (_session.saveWarning case final warning?) _saveWarning(warning),
            PlayerLockOverlay(
              locked: locked,
              alignments: const [Alignment.centerLeft],
              padding: const EdgeInsets.only(left: 20, right: 20),
              onUnlock: _unlock,
              onBlocked: () => widget.onSay(tr('已锁定，点击锁图标解锁')),
            ),
          ],
        ),
      ),
      );
    },
  );

  Widget _pausedMark(bool shown) => Positioned(
    right: 20,
    bottom: 92,
    child: IgnorePointer(
      child: AnimatedOpacity(
        opacity: shown ? 1 : 0,
        duration: Motion.of(context, Motion.short),
        curve: shown ? Motion.enter : Motion.exit,
        child: AnimatedScale(
          scale: shown ? 1 : .8,
          duration: Motion.of(context, Motion.short),
          curve: shown ? Motion.enter : Motion.exit,
          child: Container(
            width: 68,
            height: 68,
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: .4),
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.play_arrow_rounded,
              size: 42,
              color: Colors.white.withValues(alpha: .9),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _streakBadge() {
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

  Widget _controls(BuildContext context, bool visible) {
    final colors = Theme.of(context).colorScheme;
    return Stack(
      fit: StackFit.expand,
      children: [
        const IgnorePointer(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: double.infinity,
              height: 200,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x00000000), Color(0xC7000000)],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_lockable)
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 20),
              child: PlayerLockButton(locked: false, onPressed: _lock),
            ),
          ),
        Positioned(
          left: 6,
          right: 6,
          bottom: 52,
          height: 28,
          child: RepaintBoundary(
            child: PlaybackProgressBuilder(
              player: _session.player,
              active: visible,
              builder: (context) => _slider(context, colors),
            ),
          ),
        ),
        Positioned(
          left: 12,
          right: 12,
          bottom: 10,
          height: 48,
          child: LayoutBuilder(
            builder: (context, constraints) =>
                _toolbar(context, constraints.maxWidth, visible),
          ),
        ),
        if (widget.fullscreen) ...[
          const IgnorePointer(
            child: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: double.infinity,
                height: 110,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xB3000000), Color(0x00000000)],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 12,
            right: 20,
            top: 8,
            height: 56,
            child: Row(
              children: [
                _icon(
                  Icons.arrow_back_rounded,
                  tr('退出全屏'),
                  widget.onFullscreen,
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Column(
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
                          shadows: [
                            Shadow(color: Color(0x66000000), blurRadius: 2),
                          ],
                        ),
                      ),
                      Text(
                        _session.episode.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: .78),
                          fontSize: 12,
                          shadows: const [
                            Shadow(color: Color(0x66000000), blurRadius: 2),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (_session.preferences.showNetworkSpeed) ...[
                  NetworkSpeedText(
                    session: _session,
                    active: visible,
                    style: _statusStyle,
                  ),
                  const SizedBox(width: 12),
                ],
                if (_session.preferences.showClock)
                  ClockText(style: _statusStyle, active: visible),
                const SizedBox(width: 12),
                Text(_engineBadge, style: _statusStyle),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _slider(BuildContext context, ColorScheme colors) {
    final state = _session.player.state;
    final duration = state.duration;
    final max = duration.inMilliseconds > 0
        ? duration.inMilliseconds.toDouble()
        : 1.0;
    final position = (_seekValue ?? state.position.inMilliseconds.toDouble())
        .clamp(0.0, max);
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: 4,
        activeTrackColor: colors.primary,
        thumbColor: colors.primary,
        inactiveTrackColor: Colors.white.withValues(alpha: .25),
        secondaryActiveTrackColor: Colors.white.withValues(alpha: .4),
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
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
          onChangeStart: _session.ready && duration > Duration.zero
              ? (_) {
                  _hideTimer?.cancel();
                  _seekTimer?.cancel();
                  _seekTarget = null;
                }
              : null,
          onChanged: _session.ready && duration > Duration.zero
              ? (value) => setState(() => _seekValue = value)
              : null,
          onChangeEnd: (value) {
            if (_session.ready && duration > Duration.zero) {
              _seekTarget = value;
              _seekTimer?.cancel();
              _seekTimer = Timer(const Duration(seconds: 2), () {
                if (mounted) setState(_endSeek);
              });
              unawaited(_session.seekTo(Duration(milliseconds: value.round())));
            } else {
              setState(_endSeek);
            }
            widget.onSurface();
            _scheduleHide();
          },
        ),
      ),
    );
  }

  static const _statusStyle = TextStyle(
    color: Colors.white,
    fontSize: 13,
    fontWeight: FontWeight.w600,
    fontFeatures: [FontFeature.tabularFigures()],
    shadows: [Shadow(color: Color(0x99000000), blurRadius: 3)],
  );

  static const _iconSlot = 48.0;

  static TextStyle _textButtonStyle(bool bold) => TextStyle(
    fontSize: 14,
    fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
  );

  double _textWidth(String text, TextStyle style, {bool bold = false}) {
    final scaler = MediaQuery.textScalerOf(context);
    final key = (text, bold, scaler);
    final cached = _textWidthCache[key];
    if (cached != null) return cached;
    if (_textWidthCache.length > 64) _textWidthCache.clear();
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: DefaultTextStyle.of(context).style.merge(style),
      ),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final width = painter.width.ceilToDouble();
    painter.dispose();
    return _textWidthCache[key] = width;
  }

  double _textSlot(String text, {bool bold = false}) {
    final width = _textWidth(text, _textButtonStyle(bold), bold: bold) + 28;
    return width < 64 ? 64 : width;
  }

  Widget _toolbar(BuildContext context, double width, bool visible) {
    final colors = Theme.of(context).colorScheme;
    final state = _session.player.state;
    final playing = state.playing;
    final ready = _session.ready;
    final sleeping = _session.sleepAt != null || _session.sleepAtEpisodeEnd;
    final clockSample = state.duration.inSeconds >= 3600
        ? '0:00:00 / ${formatClock(state.duration)}'
        : '00:00 / ${formatClock(state.duration)}';
    final clockStyle = TextStyle(
      fontSize: 12,
      color: Colors.white.withValues(alpha: .86),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final speed = speedLabel(_session.speed);
    // 固定占位：上集/播放/下集 +（非全屏时）全屏键；全屏退出在顶栏返回键。
    var room =
        width -
        _iconSlot * (widget.fullscreen ? 3 : 4) -
        8 -
        _textWidth(clockSample, clockStyle);
    bool fits(double slot) {
      if (room < slot) {
        room = 0;
        return false;
      }
      room -= slot;
      return true;
    }

    final showEpisodes = widget.episodesButton && fits(_iconSlot);
    // 宽屏已开启时退出钮必须优先占位：窄窗下原先排在可选钮后面
    // 被挤掉，只剩右键/返回能退，用户以为卡在宽屏。触屏被右键
    // 带进宽屏时同理要给退出钮。
    final showWide =
        (!widget.touch || widget.wide) &&
        !widget.fullscreen &&
        widget.onWide != null &&
        fits(_iconSlot);
    // 投屏钮优先占位：排在倍速/画质/弹幕等可选钮之前，窄窗竖屏也不被挤掉。
    final showCast = castSupported && fits(_iconSlot);
    final showSpeed = fits(_textSlot(speed, bold: true));
    final showQuality = fits(_textSlot(_session.qualityLabel));
    final showDanmaku = _session.danmakuSupported && fits(_iconSlot + 4);
    final showVolume = !widget.touch && fits(_iconSlot);
    final showDanmakuSettings = showDanmaku && fits(_iconSlot);
    final showFit = !_session.audio && fits(_iconSlot);
    final showMiniWindow = widget.onMiniWindow != null && fits(_iconSlot);
    final showSleep = fits(_iconSlot);
    final showBackground =
        MediaControls.backgroundToggleSupported && fits(_iconSlot);
    return Row(
      children: [
        _icon(
          Icons.skip_previous_rounded,
          tr('上一集'),
          _session.hasPrevious ? () => unawaited(_session.previous()) : null,
        ),
        _icon(
          playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
          playing ? tr('暂停') : tr('播放'),
          ready ? _session.togglePlayback : null,
          size: 48,
          iconSize: 30,
          animated: true,
        ),
        _icon(
          Icons.skip_next_rounded,
          tr('下一集'),
          _session.hasNextOrSeason ? () => unawaited(_session.next()) : null,
        ),
        const SizedBox(width: 8),
        PlaybackProgressBuilder(
          player: _session.player,
          active: visible,
          listenBuffer: false,
          builder: (context) {
            final current = _session.player.state;
            final position = _seekValue != null
                ? Duration(milliseconds: _seekValue!.round())
                : current.position;
            return Text(
              '${formatClock(position)} / ${formatClock(current.duration)}',
              maxLines: 1,
              style: clockStyle,
            );
          },
        ),
        if (showDanmaku) ...[
          const SizedBox(width: 4),
          _icon(
            _session.danmakuEnabled
                ? Icons.subtitles_rounded
                : Icons.subtitles_off_rounded,
            _session.danmakuEnabled ? tr('关闭弹幕') : tr('打开弹幕'),
            () => _change(_session.toggleDanmaku),
            color: _session.danmakuEnabled ? colors.primary : null,
            animated: true,
          ),
          if (showDanmakuSettings)
            _icon(
              Icons.tune_rounded,
              tr('弹幕设置'),
              () => unawaited(_openDanmakuSettings()),
            ),
        ],
        const Spacer(),
        if (showEpisodes)
          _icon(Icons.grid_view_rounded, tr('选集'), _toggleEpisodes),
        if (showQuality)
          _popupTarget(
            _Popup.quality,
            _text(
              _session.qualityLabel,
              tr('清晰度'),
              ready && !_session.local ? () => _open(_Popup.quality) : null,
            ),
          ),
        if (showSpeed)
          _popupTarget(
            _Popup.speed,
            _text(
              speed,
              tr('倍速'),
              ready ? () => _open(_Popup.speed) : null,
              bold: true,
            ),
          ),
        if (showFit)
          _popupTarget(
            _Popup.fit,
            _icon(
              Icons.aspect_ratio_rounded,
              tr('画面比例 · {0}', [_session.videoFit.label]),
              () => _open(_Popup.fit),
              color: _session.videoFit == VideoFit.auto ? null : colors.primary,
            ),
          ),
        if (showSleep)
          _popupTarget(
            _Popup.sleep,
            _icon(
              sleeping ? Icons.bedtime_rounded : Icons.bedtime_outlined,
              sleepTimerLabel(_session),
              () => _open(_Popup.sleep),
              color: sleeping ? colors.primary : null,
              animated: true,
            ),
          ),
        if (showBackground)
          _icon(
            _session.backgroundPlayback
                ? Icons.headphones_rounded
                : Icons.headphones_outlined,
            // 听剧把后台播放顶成常开：禁用并说明，不做假开关
            // （与播放设置表一致）。
            _session.listenOnly
                ? tr('听剧模式下始终后台播放')
                : _session.backgroundPlayback
                ? tr('关闭后台播放')
                : tr('开启后台播放'),
            _session.listenOnly
                ? null
                : () => unawaited(
                    _change(() async {
                      final next = !_session.backgroundPlayback;
                      await _session.setBackgroundPlayback(next);
                      widget.onSay(next ? tr('已开启后台播放') : tr('已关闭后台播放'));
                    }),
                  ),
            color: _session.backgroundPlayback ? colors.primary : null,
            animated: true,
          ),
        if (showVolume)
          _popupTarget(
            _Popup.volume,
            _icon(
              state.volume == 0
                  ? Icons.volume_off_rounded
                  : Icons.volume_up_rounded,
              state.volume == 0 ? tr('取消静音') : tr('静音'),
              () => _session.toggleMute(),
              animated: true,
            ),
          ),
        if (showMiniWindow)
          _icon(
            Icons.picture_in_picture_alt_rounded,
            tr('画中画'),
            widget.onMiniWindow,
          ),
        if (showCast)
          _icon(Icons.cast_rounded, tr('投屏'), () {
            _close();
            unawaited(startCast(context, _session));
          }),
        if (showWide)
          _icon(
            Icons.width_wide_rounded,
            widget.wide ? tr('退出宽屏') : tr('宽屏'),
            widget.onWide,
            color: widget.wide ? colors.primary : null,
          ),
        if (!widget.fullscreen)
          _icon(
            Icons.fullscreen_rounded,
            tr('全屏'),
            widget.onFullscreen,
            animated: true,
          ),
      ],
    );
  }

  void _toggleEpisodes() {
    _close();
    setState(() => _episodesOpen = !_episodesOpen);
    if (_episodesOpen) {
      _hideTimer?.cancel();
      if (!_visible) setState(() => _visible = true);
    } else {
      widget.onSurface();
      _scheduleHide();
    }
  }

  /// 横屏/全屏选集侧栏：不用退回竖屏即可换集、换线。
  Widget _episodesPanel(BuildContext context) {
    final session = _session;
    final width = MediaQuery.sizeOf(context).width;
    return Positioned(
      top: 0,
      right: 0,
      bottom: 0,
      width: width < 420 ? width * .86 : 360,
      child: Material(
        color: const Color(0xF2141414),
        child: SafeArea(
          left: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr('选集 · 共 {0} 集', [session.detail.episodes.length]),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: _toggleEpisodes,
                      icon: const Icon(Icons.close_rounded),
                      color: Colors.white,
                      tooltip: tr('关闭'),
                    ),
                  ],
                ),
              ),
              // directPlay 跳过详情页后，全屏/宽屏选集面板也要
              // 有全季入口，与手机竖/横屏一致。
              if (session.detail.seasons.length > 1)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: PlayerSeasonStrip(
                    session: session,
                    onFailure: widget.onSay,
                  ),
                ),
              if (session.detail.playLines.length > 1)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: Wrap(
                    spacing: 9,
                    runSpacing: 9,
                    children: [
                      for (final line in session.detail.playLines)
                        ChoiceChip(
                          label: Text(line.name),
                          selected: line.id == session.detail.lineId,
                          onSelected: (_) => session.switchLine(line.id),
                        ),
                    ],
                  ),
                ),
              Expanded(
                child: EpisodeGrid(
                  episodes: session.detail.episodes,
                  current: session.index,
                  selecting: false,
                  selected: const {},
                  touch: widget.touch,
                  onSelectionChanged: () {},
                  onPick: (index) {
                    _toggleEpisodes();
                    if (index != session.index) {
                      unawaited(session.play(index));
                    }
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _popupTarget(_Popup popup, Widget child) {
    final enabled = popup != _Popup.quality || !_session.local;
    return CompositedTransformTarget(
      link: _links[popup]!,
      child: MouseRegion(
        onEnter: enabled && _session.ready ? (_) => _open(popup) : null,
        onExit: (_) => _closeLater(),
        child: child,
      ),
    );
  }

  Widget _icon(
    IconData icon,
    String label,
    VoidCallback? onPressed, {
    double size = 44,
    double iconSize = 24,
    Color? color,
    bool animated = false,
  }) {
    final button = IconButton(
      onPressed: onPressed,
      icon: animated
          ? ToggleIconSwitcher(child: Icon(icon, key: ValueKey(icon)))
          : Icon(icon),
      iconSize: iconSize,
      color: color ?? Colors.white,
      disabledColor: Colors.white.withValues(alpha: .36),
      style: IconButton.styleFrom(
        fixedSize: Size.square(size),
        overlayColor: Colors.transparent,
      ),
    );
    return Semantics(
      label: label,
      button: true,
      excludeSemantics: true,
      child: widget.touch
          ? button
          : _HoverScale(enabled: onPressed != null, child: button),
    );
  }

  Widget _text(
    String text,
    String label,
    VoidCallback? onPressed, {
    bool bold = false,
  }) {
    final button = TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        fixedSize: const Size.fromHeight(40),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        foregroundColor: Colors.white,
        disabledForegroundColor: Colors.white.withValues(alpha: .6),
        overlayColor: Colors.transparent,
        textStyle: _textButtonStyle(bold),
      ),
      child: Text(text),
    );
    return Semantics(
      label: label,
      button: true,
      child: widget.touch
          ? button
          : _HoverScale(enabled: onPressed != null, child: button),
    );
  }

  Widget _popupBody(BuildContext context, _Popup popup) {
    final body = switch (popup) {
      _Popup.volume => _volume(context),
      _Popup.speed => SizedBox(
        width: 260,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _options<double>(
              values: playbackSpeeds.reversed.toList(),
              selected: _session.speed,
              label: speedLabel,
              onSelected: (value) => _change(() => _session.setSpeed(value)),
            ),
            CustomSpeedSlider(
              speed: _session.speed,
              dark: true,
              onSelected: (speed) => _change(() => _session.setSpeed(speed)),
            ),
          ],
        ),
      ),
      _Popup.quality => _options<int>(
        values: [..._session.qualities, 0],
        selected: _session.quality,
        label: (value) => value == 0 ? tr('自动') : '${value}P',
        onSelected: (value) => _change(() => _session.setQuality(value)),
      ),
      _Popup.fit => _options<VideoFit>(
        values: VideoFit.values,
        selected: _session.videoFit,
        label: (value) => value.label,
        onSelected: (value) => _change(() => _session.setVideoFit(value)),
      ),
      _Popup.sleep => _options<SleepChoice>(
        values: sleepChoices,
        selected: sleepChoices.firstWhere(
          (choice) => choice.selected(_session),
        ),
        label: (value) => value.label,
        onSelected: (value) => _change(() async => value.apply(_session)),
      ),
    };
    return Material(
      color: const Color(0xE0141414),
      borderRadius: BorderRadius.circular(12),
      child: Padding(padding: const EdgeInsets.all(6), child: body),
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
              hoverColor: Colors.white.withValues(alpha: .14),
              onTap: () => onSelected(value),
              child: Container(
                height: 36,
                constraints: const BoxConstraints(minWidth: 72),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                child: Text(
                  label(value),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: value == selected
                        ? FontWeight.w600
                        : FontWeight.w600,
                    color: value == selected ? colors.primary : Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _volume(BuildContext context) {
    final volume = _session.player.state.volume.clamp(0.0, _session.volumeMax);
    return SizedBox(
      width: 44,
      height: 156,
      child: Column(
        children: [
          Text(
            volume > 100 ? '${volume.round()}%' : '${volume.round()}',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
          Expanded(
            child: RotatedBox(
              quarterTurns: -1,
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 4,
                  activeTrackColor: Colors.white,
                  thumbColor: Colors.white,
                  inactiveTrackColor: Colors.white.withValues(alpha: .25),
                  thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 7,
                  ),
                  overlayShape: const RoundSliderOverlayShape(
                    overlayRadius: 12,
                  ),
                ),
                child: ContainedSlider(
                  slider: Slider(
                    value: volume,
                    max: _session.volumeMax,
                    semanticFormatterCallback: (value) =>
                        tr('音量 {0}%', [value.round()]),
                    onChanged: _session.setVolume,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _hint() => ValueListenableBuilder(
    valueListenable: widget.hint,
    builder: (context, hint, _) {
      final boosting = _session.boosting;
      final text = boosting ? tr('倍速播放中') : hint;
      return FadePresence(
        child: text.isEmpty
            ? null
            : IgnorePointer(
                child: Align(
                  alignment: const Alignment(0, -.5),
                  child: AnimatedContainer(
                    duration: Motion.of(context, Motion.medium),
                    curve: Motion.standard,
                    padding: boosting
                        ? const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          )
                        : const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(
                        alpha: boosting ? .6 : .72,
                      ),
                      borderRadius: BorderRadius.circular(boosting ? 10 : 12),
                    ),
                    child: Text(
                      text,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: boosting ? 13 : 14,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
      );
    },
  );

  Widget _saveWarning(String warning) => Positioned(
    top: 12,
    left: 12,
    right: 12,
    child: Align(
      alignment: Alignment.topCenter,
      child: Material(
        color: const Color(0xE6322424),
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  warning,
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                ),
              ),
              TextButton(
                onPressed: _session.saveProgress,
                child: Text(tr('重试保存')),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class PlaybackProgressBuilder extends StatefulWidget {
  const PlaybackProgressBuilder({
    super.key,
    required this.player,
    required this.builder,
    this.active = true,
    this.listenBuffer = true,
    this.minInterval = Duration.zero,
  });
  final Player player;
  final WidgetBuilder builder;
  final bool active;
  final bool listenBuffer;
  final Duration minInterval;

  @override
  State<PlaybackProgressBuilder> createState() =>
      _PlaybackProgressBuilderState();
}

class _PlaybackProgressBuilderState extends State<PlaybackProgressBuilder> {
  final List<StreamSubscription<Duration>> _subscriptions = [];
  final Stopwatch _throttle = Stopwatch();
  AndroidExoPlayer? _highFreqTarget;

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void didUpdateWidget(PlaybackProgressBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.player, widget.player) ||
        oldWidget.active != widget.active ||
        oldWidget.listenBuffer != widget.listenBuffer ||
        oldWidget.minInterval != widget.minInterval) {
      _listen();
    }
  }

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }

  void _listen() {
    _cancel();
    if (!widget.active) return;
    if (widget.minInterval < const Duration(seconds: 1)) {
      final platform = widget.player.platform;
      if (platform is AndroidExoPlayer) {
        _highFreqTarget = platform;
        platform.addProgressConsumer();
      }
    }
    final stream = widget.player.stream;
    final streams = [stream.position, if (widget.listenBuffer) stream.buffer];
    for (final changes in streams) {
      _subscriptions.add(changes.listen(_onProgress));
    }
  }

  void _onProgress(Duration _) {
    if (!mounted) return;
    final interval = widget.minInterval;
    if (interval > Duration.zero) {
      if (_throttle.isRunning && _throttle.elapsed < interval) return;
      _throttle
        ..reset()
        ..start();
    }
    setState(() {});
  }

  void _cancel() {
    final target = _highFreqTarget;
    if (target != null) {
      _highFreqTarget = null;
      target.removeProgressConsumer();
    }
    _throttle
      ..stop()
      ..reset();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

class PlaybackLoading extends StatelessWidget {
  const PlaybackLoading({super.key, required this.session});
  final PlaybackSession session;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Colors.black.withValues(alpha: .78),
    child: Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(
            session.loadingMessage,
            style: const TextStyle(color: Colors.white, fontSize: 14),
          ),
        ],
      ),
    ),
  );
}

class PlaybackFailure extends StatelessWidget {
  const PlaybackFailure({
    super.key,
    required this.session,
    required this.error,
    this.retryFocus,
  });
  final PlaybackSession session;
  final String error;
  final FocusNode? retryFocus;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ColoredBox(
      color: Colors.black.withValues(alpha: .9),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.play_disabled_rounded,
                size: 48,
                color: colors.primary,
              ),
              const SizedBox(height: 16),
              Text(
                tr('暂时无法播放'),
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Text(
                  error,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: .78),
                    fontSize: 14,
                    height: 1.5,
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Wrap(
                spacing: 12,
                runSpacing: 9,
                alignment: WrapAlignment.center,
                children: [
                  if (session.verifyRequired)
                    FilledButton(
                      focusNode: retryFocus,
                      onPressed: () => openPage<void>(
                        context,
                        (_) => const LoginVerifyView(),
                      ),
                      child: Text(tr('去验证')),
                    )
                  else if (session.loginRequired &&
                      sourceAccountAvailable(session.detail.drama.source))
                    FilledButton(
                      focusNode: retryFocus,
                      onPressed: () async {
                        if (await showSourceAccountLogin(
                              context,
                              source: session.detail.drama.source,
                            ) !=
                            null) {
                          await session.retry();
                        }
                      },
                      child: Text(tr('去登录')),
                    )
                  else
                    FilledButton(
                      focusNode: retryFocus,
                      onPressed: session.retry,
                      child: Text(
                        session.localFailure ? tr('重试本地播放') : tr('重试'),
                      ),
                    ),
                  if (!session.loginRequired && session.currentPosition > 0)
                    TextButton(
                      onPressed: session.retryFromStart,
                      child: Text(tr('从头播放')),
                    ),
                  if (session.localFailure)
                    TextButton(
                      onPressed: session.switchOnline,
                      child: Text(tr('改为在线播放')),
                    ),
                  // 报错浮层盖住全部播控：手动换线/换源入口
                  // 必须在这里给，否则失败模式关闭时文案说
                  // 可手动换、实际无处可点（directPlay 跳过
                  // 详情页后更没有详情页的换源入口）。
                  if (session.canSwitchSourceManually)
                    TextButton(
                      onPressed: () =>
                          unawaited(session.switchSourceManually()),
                      child: Text(tr('换源播放')),
                    ),
                ],
              ),
              if (!session.loginRequired &&
                  session.detail.playLines.length > 1) ...[
                const SizedBox(height: 16),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: PlayLineChips(
                    lines: session.detail.playLines,
                    currentId: session.detail.lineId,
                    onSelected: session.switchLine,
                  ),
                ),
              ],
              if (session.detail.seasons.length > 1) ...[
                const SizedBox(height: 16),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: PlayerSeasonStrip(
                    session: session,
                    onFailure: (message) => ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(SnackBar(content: Text(message))),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _HoverScale extends StatefulWidget {
  const _HoverScale({required this.enabled, required this.child});
  final bool enabled;
  final Widget child;

  @override
  State<_HoverScale> createState() => _HoverScaleState();
}

class _HoverScaleState extends State<_HoverScale> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _hovered = true),
    onExit: (_) => setState(() => _hovered = false),
    child: AnimatedScale(
      scale: _hovered && widget.enabled ? 1.15 : 1,
      duration: const Duration(milliseconds: 120),
      child: widget.child,
    ),
  );
}

class _PopupEnter extends StatelessWidget {
  const _PopupEnter({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final duration = Motion.of(context, Motion.short);
    if (duration == Duration.zero) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: duration,
      curve: Motion.enter,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.scale(
          scale: .9 + .1 * t,
          alignment: Alignment.bottomCenter,
          child: child,
        ),
      ),
      child: child,
    );
  }
}

/// 内嵌播放器（非全屏）的左右滑动快进。
/// 用 Listener 旁听原始指针，包在视频外面，所以「按住画面再左右拖」一定收得到，
/// 也不参与手势竞争 —— 点击照常穿透去唤控制条。
class _EmbeddedSwipeSeek extends StatefulWidget {
  const _EmbeddedSwipeSeek({
    required this.session,
    required this.enabled,
    required this.child,
  });

  final PlaybackSession session;
  final bool enabled;
  final Widget child;

  @override
  State<_EmbeddedSwipeSeek> createState() => _EmbeddedSwipeSeekState();
}

class _EmbeddedSwipeSeekState extends State<_EmbeddedSwipeSeek> {
  final ValueNotifier<int?> _hint = ValueNotifier<int?>(null);
  Offset? _origin;
  bool _seeking = false;
  int _base = 0;

  PlaybackSession get _session => widget.session;

  int get _duration => _session.player.state.duration.inMilliseconds;

  void _down(PointerDownEvent event) {
    if (!widget.enabled) return;
    _origin = event.position;
    _seeking = false;
  }

  void _move(PointerMoveEvent event) {
    final origin = _origin;
    if (origin == null || !widget.enabled || _session.locked) return;
    final delta = event.position - origin;
    if (!_seeking) {
      if (delta.dx.abs() < 12 || delta.dx.abs() < delta.dy.abs()) return;
      if (_duration <= 0) return;
      _seeking = true;
      _base = _session.player.state.position.inMilliseconds;
    }
    final total = _duration;
    if (total <= 0) return;
    final width = context.size?.width ?? MediaQuery.sizeOf(context).width;
    if (width <= 0) return;
    final span = math.min(total, 120000);
    final target = (_base + delta.dx / width * span)
        .round()
        .clamp(0, total)
        .toInt();
    if (_hint.value != target) _hint.value = target;
  }

  void _up(PointerEvent _) {
    final seeking = _seeking;
    final target = _hint.value;
    _origin = null;
    _seeking = false;
    _hint.value = null;
    if (!seeking || target == null) return;
    unawaited(_session.seekTo(Duration(milliseconds: target)));
  }

  String _clock(int milliseconds) {
    final total = (milliseconds / 1000).round();
    return '${(total ~/ 60).toString().padLeft(2, '0')}:'
        '${(total % 60).toString().padLeft(2, '0')}';
  }

  @override
  void dispose() {
    _hint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _down,
      onPointerMove: _move,
      onPointerUp: _up,
      onPointerCancel: _up,
      child: ValueListenableBuilder<int?>(
        valueListenable: _hint,
        builder: (context, target, _) => Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            if (target != null)
              Center(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: .62),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 8,
                        children: [
                          const Icon(
                            Icons.fast_forward_rounded,
                            color: Colors.white,
                            size: 18,
                          ),
                          Text(
                            _clock(target),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
