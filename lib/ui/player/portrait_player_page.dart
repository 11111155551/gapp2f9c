import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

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
import '../widgets/follow_button.dart';
import 'cast_page.dart';
import 'danmaku_overlay.dart';
import 'episode_grid.dart';
import 'fade_presence.dart';
import 'mini_player.dart';
import 'playback_sheets.dart';
import 'playback_handle.dart';
import 'player_home_button.dart';
import 'player_controls.dart';
import 'player_lock.dart';
import 'player_season_strip.dart';
import 'player_surface.dart';
import 'player_input.dart';
import 'player_video.dart';
import '../v3/v3_tokens.dart';
import 'swipe_controls.dart';

const _maskHeight = 68.0;

String _status(Drama drama) =>
    drama.releaseLabel == tr('状态未知') ? '' : '${drama.releaseLabel} · ';

class PortraitPlayerPage extends StatefulWidget {
  const PortraitPlayerPage({
    super.key,
    required this.store,
    required this.handle,
    this.onFullscreen,
    this.onShortcutFullscreen,
    this.onMiniWindow,
    this.videoVisible = true,
  });
  final LocalStore store;
  final PlaybackHandle handle;
  final VoidCallback? onFullscreen;
  final VoidCallback? onShortcutFullscreen;
  final VoidCallback? onMiniWindow;
  final bool videoVisible;

  @override
  State<PortraitPlayerPage> createState() => _PortraitPlayerPageState();
}

class _PortraitPlayerPageState extends State<PortraitPlayerPage>
    with WidgetsBindingObserver {
  late final _pages = PageController(initialPage: _session.index);
  late final _inputs = PlayerInputController(
    session: () => _session,
    scope: PlayerInputScope.portrait,
    onFullscreen: widget.onShortcutFullscreen ?? widget.onFullscreen,
    onHint: _say,
  );
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  Player? _bound;
  Timer? _hintTimer;
  Timer? _tapTimer;
  String _hint = '';
  bool _scrolling = false;
  bool _edgeHinted = false;
  bool _holding = false;
  int _sheets = 0;
  bool _lockArmed = false;
  int _heldIndex = -1;
  bool _dragging = false;
  double? _seekValue;
  double? _seekTarget;
  Timer? _seekTimer;
  Timer? _idleTimer;
  bool _idle = false;
  bool _quietSwitch = false;
  late bool _lastPaused = _session.paused;
  late int _lastIndex = _session.index;
  bool _immersive = false;
  EdgeInsets _bars = EdgeInsets.zero;
  final _pointers = <int, Offset>{};
  double? _pinchFrom;
  double _pinchBase = 1;
  double _zoom = 1;
  bool _snapping = false;
  // 左右滑动快进快退：只旁听指针，不参与手势竞争，
  // 所以控制条盖在画面上时也能滑，也不会把按钮点击吃掉。
  final ValueNotifier<int?> _swipeHint = ValueNotifier<int?>(null);
  Offset? _swipeOrigin;
  bool _swipeSeeking = false;
  int _swipeBase = 0;

  PlaybackSession get _session => widget.handle.session;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session.addListener(_changed);
    _bind();
    _wake();
  }

  void _swipeDown(PointerDownEvent event) {
    _swipeOrigin = event.position;
    _swipeSeeking = false;
  }

  void _swipeMove(PointerMoveEvent event) {
    final origin = _swipeOrigin;
    if (origin == null || _session.locked) return;
    final delta = event.position - origin;
    if (!_swipeSeeking) {
      if (delta.dx.abs() < 18 || delta.dx.abs() < delta.dy.abs() * 1.2) return;
      final duration = _session.player.state.duration.inMilliseconds;
      if (!_session.ready || duration <= 0) return;
      _swipeSeeking = true;
      _swipeBase = _session.player.state.position.inMilliseconds;
    }
    final duration = _session.player.state.duration.inMilliseconds;
    final width = MediaQuery.sizeOf(context).width;
    final span = math.min(duration, 180000);
    final target = (_swipeBase + delta.dx / width * span)
        .round()
        .clamp(0, duration)
        .toInt();
    _swipeHint.value = target;
  }

  void _swipeUp(PointerEvent _) {
    final seeking = _swipeSeeking;
    final target = _swipeHint.value;
    _swipeOrigin = null;
    _swipeSeeking = false;
    _swipeHint.value = null;
    if (seeking && target != null) {
      unawaited(_session.seekTo(Duration(milliseconds: target)));
    }
  }

  String _swipeClock(int milliseconds) {
    final total = (milliseconds / 1000).round();
    final minutes = total ~/ 60;
    final seconds = total % 60;
    return '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }

  Widget _swipeLayer() {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _swipeDown,
      onPointerMove: _swipeMove,
      onPointerUp: _swipeUp,
      onPointerCancel: _swipeUp,
      child: ValueListenableBuilder<int?>(
        valueListenable: _swipeHint,
        builder: (context, target, _) {
          if (target == null) return const SizedBox.expand();
          return Center(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: .62),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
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
                        _swipeClock(target),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  @override

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _session.removeListener(_changed);
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _swipeHint.dispose();
    _hintTimer?.cancel();
    _tapTimer?.cancel();
    _seekTimer?.cancel();
    _idleTimer?.cancel();
    if (_immersive) {
      unawaited(
        SystemChrome.setEnabledSystemUIMode(
          SystemUiMode.edgeToEdge,
        ).catchError((Object _) {}),
      );
    }
    _pages.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      _session.setForeground(playerVisible(state));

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
        }
      }),
    );
    for (final changes in [stream.duration, stream.buffering, stream.playing]) {
      _subscriptions.add(changes.listen((_) => _refresh()));
    }
  }

  void _changed() {
    _bind();
    if (_holding && _session.index != _heldIndex) _pressEnd();
    if (!_scrolling &&
        _pages.hasClients &&
        _pages.page?.round() != _session.index) {
      _pages.jumpToPage(_session.index);
    }
    _refresh();
  }

  void _wake() {
    _idleTimer?.cancel();
    _idle = false;
    _quietSwitch = false;
    _idleTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _idle = true);
    });
  }

  bool get _chromeShown =>
      !_session.locked &&
      (!_session.store.playbackPreferences.autoHideControls ||
          !_idle ||
          _dragging ||
          _session.paused ||
          _session.error != null ||
          _session.loading && !_quietSwitch);

  void _lock() {
    if (_holding) _pressEnd();
    _tapTimer?.cancel();
    _tapTimer = null;
    unawaited(HapticFeedback.selectionClick());
    _session.setLocked(true);
    _say(tr('已锁定，点屏幕显示锁图标'));
  }

  void _unlock() {
    unawaited(HapticFeedback.selectionClick());
    _session.setLocked(false);
    _wake();
    _say(tr('已解锁'));
  }

  /// 连点两下才暂停/播放；单点只唤出控件，不做播放状态切换。
  /// （此前单点即暂停，误触很烦；双击改判为暂停，全屏走按钮。）
  void _tap() {
    if (_tapTimer?.isActive ?? false) {
      _tapTimer!.cancel();
      _tapTimer = null;
      setState(_wake);
      _session.togglePlayback();
      return;
    }
    setState(_wake);
    _tapTimer = Timer(const Duration(milliseconds: 400), () {
      _tapTimer = null;
    });
  }

  void _syncSystemBars() {
    final immersive =
        !desktopPlatform &&
        _session.store.playbackPreferences.hideSystemBars &&
        !_chromeShown;
    if (immersive == _immersive) return;
    _immersive = immersive;
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        immersive ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ).catchError((Object _) {}),
    );
  }

  Widget _chrome(Widget child) {
    final shown = _chromeShown;
    return IgnorePointer(
      ignoring: !shown,
      child: AnimatedOpacity(
        opacity: shown ? 1 : 0,
        duration: Motion.of(context, Motion.medium),
        curve: Motion.standard,
        child: child,
      ),
    );
  }

  void _refresh() {
    final switched = _session.index != _lastIndex;
    if (_session.paused != _lastPaused || switched) {
      final quiet = switched && _idle && !_session.paused;
      _lastPaused = _session.paused;
      _lastIndex = _session.index;
      if (quiet) {
        _quietSwitch = true;
      } else {
        _wake();
      }
    }
    if (mounted) setState(() {});
  }

  void _endSeek() {
    _seekTimer?.cancel();
    _seekTarget = null;
    _seekValue = null;
  }

  void _say(String text) {
    _hintTimer?.cancel();
    setState(() => _hint = text);
    _hintTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _hint = '');
    });
  }

  bool _scrolled(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    final metrics = notification.metrics;
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _edgeHinted = false;
      setState(() => _scrolling = true);
    } else if (notification is ScrollUpdateNotification && _scrolling) {
      if (!_edgeHinted && metrics.pixels < metrics.minScrollExtent - 40) {
        _edgeHinted = true;
        _say(tr('已经是第一集'));
      } else if (!_edgeHinted &&
          metrics.pixels > metrics.maxScrollExtent + 40) {
        _edgeHinted = true;
        _say(tr('已经是最后一集'));
      }
    } else if (notification is ScrollEndNotification) {
      final page = (metrics.pixels / metrics.viewportDimension).round();
      if (_scrolling) setState(() => _scrolling = false);
      if (page != _session.index &&
          page >= 0 &&
          page < _session.detail.episodes.length) {
        unawaited(_session.play(page));
        setState(_wake);
      }
    }
    return false;
  }

  double _fitWidth(VideoFit fit, Size video) => fit
      .size(
        MediaQuery.sizeOf(context),
        video,
        MediaQuery.devicePixelRatioOf(context),
      )
      .width;

  (double, double) get _zoomRange {
    final video = _session.videoSize;
    if (video == null || _session.audio || MediaQuery.sizeOf(context).isEmpty) {
      return (1, 1);
    }
    final width = _fitWidth(_session.videoFit, video);
    return (
      _fitWidth(VideoFit.auto, video) / width,
      _fitWidth(VideoFit.crop, video) / width,
    );
  }

  bool get _pinching => _pinchFrom != null;

  double get _span {
    final [first, second, ...] = _pointers.values.toList();
    return (first - second).distance;
  }

  void _pointerDown(PointerDownEvent event) {
    if (_session.locked) return;
    _pointers[event.pointer] = event.position;
    if (_pointers.length != 2) return;
    if (_holding) _pressEnd();
    setState(() {
      _pinchFrom = math.max(_span, 1);
      _pinchBase = _zoom;
    });
  }

  void _pointerMove(PointerMoveEvent event) {
    if (_session.locked) return;
    if (!_pointers.containsKey(event.pointer)) return;
    _pointers[event.pointer] = event.position;
    final from = _pinchFrom;
    if (from == null || _pointers.length != 2) return;
    final (low, high) = _zoomRange;
    setState(() => _zoom = (_pinchBase * _span / from).clamp(low, high));
  }

  void _pointerUp(PointerEvent event) {
    final from = _pinchFrom;
    if (from != null && _pointers.length == 2) _settleZoom();
    _pointers.remove(event.pointer);
    if (_pointers.isEmpty && from != null) setState(() => _pinchFrom = null);
  }

  void _settleZoom() {
    final fit = _session.videoFit;
    final video = _session.videoSize;
    final (low, high) = _zoomRange;
    final threshold = fit == VideoFit.crop
        ? high - (high - low) * .3
        : low + (high - low) * .3;
    final target =
        video == null || high - low <= .01 || (_zoom - _pinchBase).abs() < .05
        ? fit
        : _zoom > threshold
        ? VideoFit.crop
        : VideoFit.auto;
    if (target == fit) return setState(() => _zoom = 1);
    setState(() {
      _snapping = true;
      _zoom *= _fitWidth(fit, video!) / _fitWidth(target, video);
    });
    unawaited(
      _session.setVideoFit(target).catchError((Object _) => _saveFailed()),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() {
        _snapping = false;
        _zoom = 1;
      });
    });
    unawaited(HapticFeedback.selectionClick());
    _say(target == VideoFit.crop ? tr('画面比例：裁切，双指捏合恢复') : tr('画面比例：自动'));
  }

  void _pressStart(LongPressStartDetails details, double width) {
    final x = details.localPosition.dx;
    if (x < width / 5 || x > width * 4 / 5) {
      if (!_session.boostLocked) _session.holdBoost();
      unawaited(HapticFeedback.selectionClick());
      setState(() {
        _holding = true;
        _heldIndex = _session.index;
        _lockArmed = false;
      });
    } else {
      unawaited(HapticFeedback.selectionClick());
      unawaited(_openSettings());
    }
  }

  void _pressMove(LongPressMoveUpdateDetails details) {
    if (!_holding) return;
    final height = MediaQuery.sizeOf(context).height;
    final armed =
        details.localOffsetFromOrigin.dy >= height / 3 ||
        details.globalPosition.dy >= height - _bars.bottom - _maskHeight;
    if (armed != _lockArmed) {
      unawaited(HapticFeedback.selectionClick());
      setState(() => _lockArmed = armed);
    }
  }

  void _pressEnd() {
    if (!_holding) return;
    if (_lockArmed) {
      _session.setBoostLocked(!_session.boostLocked);
    } else if (!_session.boostLocked) {
      _session.endBoost();
    }
    setState(() {
      _holding = false;
      _lockArmed = false;
    });
  }

  Future<void> _sheet(WidgetBuilder builder, {bool fitContent = false}) async {
    // 连点选集/设置不能叠两个 modal sheet。
    if (_sheets > 0) return;
    setState(() => _sheets++);
    try {
      await showPlayerSheet(
        context,
        builder,
        fitContent: fitContent,
        barrierColor: Colors.transparent,
      );
    } finally {
      if (mounted) setState(() => _sheets--);
    }
  }

  Future<void> _openSettings([PlaybackSettingsSection? section]) => _sheet(
    (_) => PlaybackSettings(
      session: _session,
      onFailure: _saveFailed,
      onMiniWindow: widget.onMiniWindow,
      section: section,
      // 小窗在顶栏、投屏在底胶囊（v3），设置表不重复这两行；
      // 非 v3 表面无投屏钮，保留设置表里的唯一入口。
      showMiniWindow: false,
      showCast: !_v3,
    ),
  );

  Future<void> _openEpisodes() => _sheet(
    (_) => EpisodeSheet(
      session: _session,
      // 换季在 EpisodeSheet 表头季胶囊内联切换，不二次弹窗。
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

  void _saveFailed() {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('播放偏好未能保存，请重试'))));
  }

  @override
  Widget build(BuildContext context) {
    final dark = playerTheme(context);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: AppTheme.systemBars(Brightness.dark),
      child: Theme(
        data: dark,
        child: DesktopPlayerShortcuts(
          controller: _inputs,
          repeatSeek: false,
          child: PopScope(
            canPop: !_session.locked,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) _say(tr('已锁定，点屏幕显示锁图标'));
            },
            child: Scaffold(
              backgroundColor: Colors.black,
              body: Stack(
                fit: StackFit.expand,
                children: [
                  Listener(
                    onPointerDown: _pointerDown,
                    onPointerMove: _pointerMove,
                    onPointerUp: _pointerUp,
                    onPointerCancel: _pointerUp,
                    child: NotificationListener<ScrollNotification>(
                      onNotification: _scrolled,
                      child: PageView.builder(
                        controller: _pages,
                        scrollDirection: Axis.vertical,
                        physics: _pinching || _session.locked
                            ? const NeverScrollableScrollPhysics()
                            : const _PagePhysics(),
                        itemCount: _session.detail.episodes.length,
                        itemBuilder: _page,
                      ),
                    ),
                  ),
                  RepaintBoundary(
                    child: IgnorePointer(
                      ignoring: _scrolling,
                      child: _controls(context),
                    ),
                  ),
                  PlayerLockOverlay(
                    locked: _session.locked,
                    alignments: const [Alignment.topRight],
                    padding: EdgeInsets.only(
                      top: _bars.top + 6,
                      right: _bars.right + 12,
                    ),
                    onUnlock: _unlock,
                    onBlocked: () => _say(tr('已锁定，点击锁图标解锁')),
                  ),
                  _swipeLayer(),
                  IgnorePointer(
                    child: AnimatedOpacity(
                      opacity: _sheets > 0 ? 1 : 0,
                      duration: Motion.of(context, Motion.medium),
                      child: const ColoredBox(color: Colors.black54),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _page(BuildContext context, int index) {
    final session = _session;
    final current = index == session.index;
    final player = current
        ? session.player
        : index == session.standbyIndex
        ? session.standby
        : null;
    final waiting = player == null || current && session.loading;
    return PlayerPointerRegion(
      controller: _inputs,
      enabled: !_session.locked,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (!waiting)
            RepaintBoundary(
              child: _zoom == 1 && !_pinching && !_snapping
                  ? PlayerVideo(
                      key: ValueKey(player),
                      handle: widget.handle,
                      player: player,
                      fit: session.videoFit,
                      visible: widget.videoVisible,
                    )
                  : ClipRect(
                      child: AnimatedScale(
                        scale: _zoom,
                        duration: _pinching || _snapping
                            ? Duration.zero
                            : Motion.of(context, Motion.medium),
                        curve: Motion.standard,
                        child: PlayerVideo(
                          key: ValueKey(player),
                          handle: widget.handle,
                          player: player,
                          fit: session.videoFit,
                          visible: widget.videoVisible,
                        ),
                      ),
                    ),
            ),
          FadePresence(
            duration: Motion.medium,
            child: waiting
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 16,
                      children: [
                        Text(
                          tr('第 {0} 集', [
                            session.detail.episodes[index].number,
                          ]),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 22,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        if (current) const CircularProgressIndicator(),
                      ],
                    ),
                  )
                : null,
          ),
          if (current) ...[
            DanmakuOverlay(
              key: const ValueKey('danmaku'),
              controller: session.danmaku,
              video: session.videoSize,
              fit: session.videoFit,
              style: session.danmakuStyle,
              topLimit: (session.videoSize?.aspectRatio ?? 0) > 1
                  ? math.max(_bars.top, MediaQuery.paddingOf(context).top) + 56
                  : null,
            ),
            SwipeControls(
              key: const ValueKey('gestures'),
              session: session,
              enabled: !_pinching && !_session.locked,
              child: LayoutBuilder(
                builder: (context, constraints) => GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _pinching || _session.locked ? null : _tap,
                  onLongPressStart: _pinching || _session.locked
                      ? null
                      : (details) => _pressStart(details, constraints.maxWidth),
                  onLongPressMoveUpdate: _session.locked ? null : _pressMove,
                  onLongPressEnd: _session.locked ? null : (_) => _pressEnd(),
                  onLongPressCancel: _session.locked ? null : _pressEnd,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  bool get _v3 => widget.store.v3Ui;

  Widget _controls(BuildContext context) {
    final session = _session;
    final live = MediaQuery.paddingOf(context);
    final padding = _bars = EdgeInsets.only(
      left: live.left,
      top: math.max(_bars.top, live.top),
      right: live.right,
      bottom: math.max(_bars.bottom, live.bottom),
    );
    final left = padding.left;
    final right = padding.right;
    final bottom = padding.bottom;
    final locked = session.boostLocked;
    _syncSystemBars();
    return Stack(
      fit: StackFit.expand,
      children: [
        _chrome(
          Stack(
            fit: StackFit.expand,
            children: [
              const IgnorePointer(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: _Shade(height: 130, top: true),
                ),
              ),
              const IgnorePointer(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: _Shade(height: 300, top: false),
                ),
              ),
              Positioned(
                key: const ValueKey('header'),
                left: left + 4,
                right: right + 12,
                top: padding.top,
                height: 56,
                child: _header(),
              ),
              if (_v3)
                _bottomCard(context, left: left, right: right, bottom: bottom)
              else ...[
                if (session.detail.seasons.length > 1)
                  Positioned(
                    key: const ValueKey('seasons'),
                    left: left + 16,
                    right: right + 16,
                    bottom: bottom + 100,
                    height: 36,
                    child: PlayerSeasonStrip(
                      session: session,
                      onInteract: () => setState(_wake),
                      onFailure: _say,
                    ),
                  ),
                Positioned(
                  key: const ValueKey('progress'),
                  left: left + 16,
                  right: right + 16,
                  bottom: bottom + 60,
                  height: 32,
                  child: _progress(context),
                ),
                Positioned(
                  key: const ValueKey('episodes'),
                  left: left + 16,
                  right: right + (widget.onFullscreen == null ? 16 : 68),
                  bottom: bottom + 16,
                  height: 44,
                  child: _episodeStrip(),
                ),
                if (widget.onFullscreen case final onFullscreen?)
                  Positioned(
                    key: const ValueKey('fullscreen'),
                    right: right + 16,
                    bottom: bottom + 16,
                    width: 44,
                    height: 44,
                    child: IconButton(
                      onPressed: () {
                        setState(_wake);
                        onFullscreen();
                      },
                      icon: const Icon(Icons.fullscreen_rounded),
                      color: Colors.white,
                      tooltip: tr('全屏'),
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.white.withValues(alpha: .14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
        Center(
          child: FadePresence(
            scaleFrom: .8,
            child: session.ready && session.paused
                ? IgnorePointer(
                    child: Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: _v3
                            ? V3.pillWhite
                            : Colors.black.withValues(alpha: .35),
                        shape: BoxShape.circle,
                        boxShadow: _v3
                            ? const [
                                BoxShadow(
                                  color: Color(0x40000000),
                                  blurRadius: 28,
                                  offset: Offset(0, 10),
                                ),
                              ]
                            : null,
                      ),
                      child: Icon(
                        Icons.play_arrow_rounded,
                        size: 44,
                        color: _v3
                            ? V3.onPillWhite
                            : Colors.white.withValues(alpha: .9),
                      ),
                    ),
                  )
                : null,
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
          child: switch (session.error) {
            final error? => PlaybackFailure(session: session, error: error),
            null => null,
          },
        ),
        if (bottom > 0)
          Positioned(
            key: const ValueKey('system-gesture-guard'),
            left: 0,
            right: 0,
            bottom: 0,
            height: bottom,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: session.locked ? null : session.togglePlayback,
              onVerticalDragStart: session.locked ? null : (_) {},
            ),
          ),
        Positioned(
          left: left,
          right: right,
          bottom:
              bottom +
              (_v3 ? 250 : 140) +
              (session.detail.seasons.length > 1 ? 46 : 0),
          child: FadePresence(
            scaleFrom: .9,
            child: _dragging
                ? IgnorePointer(
                    child: Center(child: _seekBubble(_seekValue ?? 0)),
                  )
                : null,
          ),
        ),
        Positioned(
          left: left,
          right: right,
          top: padding.top + 76,
          child: FadePresence(
            child: _holding
                ? IgnorePointer(child: Center(child: _boostBadge()))
                : null,
          ),
        ),
        if (_holding) ...[
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: bottom + _maskHeight,
            child: IgnorePointer(
              child: ColoredBox(
                color: Colors.black,
                child: Padding(
                  padding: EdgeInsets.only(bottom: bottom),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    spacing: 8,
                    children: [
                      Icon(
                        !_lockArmed
                            ? Icons.fast_forward_rounded
                            : locked
                            ? Icons.lock_open_rounded
                            : Icons.lock_rounded,
                        size: 20,
                        color: Colors.white,
                      ),
                      Text(
                        tr(
                          switch ((_lockArmed, locked)) {
                            (true, true) => '松手取消 {0}',
                            (true, false) => '松手锁定 {0}',
                            (false, true) => '下滑松手取消 {0}',
                            (false, false) => '下滑松手锁定 {0}',
                          },
                          [session.store.playbackPreferences.boostLabel],
                        ),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
        FadePresence(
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
        if (session.saveWarning case final warning?)
          Positioned(
            top: padding.top + 64,
            left: left + 12,
            right: right + 12,
            child: Material(
              color: const Color(0xE6322424),
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        warning,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: session.saveProgress,
                      child: Text(tr('重试保存')),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 竖屏底部控制区：与横屏小窗/全屏同一套控件、同一顺序——
  /// 进度+时间、双玻璃胶囊（左播放/上一集/下一集，右选集/全屏）、
  /// 倍速/清晰度/弹幕/设置四方卡（横屏宽度够时是胶囊文字/图标，
  /// 竖屏空间大用带字卡，顺序图标一致）、投屏胶囊。
  /// 小窗在顶栏（与横屏一致），不再占底胶囊；选集/上/下集只出现一次。
  Widget _bottomCard(
    BuildContext context, {
    required double left,
    required double right,
    required double bottom,
  }) {
    final session = _session;
    return Positioned(
      key: const ValueKey('bottom-card'),
      left: left + 14,
      right: right + 14,
      bottom: bottom + 10,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          if (session.detail.seasons.length > 1)
            PlayerSeasonStrip(
              session: session,
              onInteract: () => setState(_wake),
              onFailure: _say,
            ),
          Row(
            spacing: 10,
            children: [
              Expanded(child: SizedBox(height: 28, child: _progress(context))),
              PlaybackProgressBuilder(
                player: session.player,
                active: _chromeShown,
                listenBuffer: false,
                builder: (context) {
                  final state = session.player.state;
                  final position = _seekValue != null
                      ? Duration(milliseconds: _seekValue!.round())
                      : state.position;
                  return Text(
                    '${formatClock(position)} / ${formatClock(state.duration)}',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: .86),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  );
                },
              ),
            ],
          ),
          Row(
            children: [
              _capsule([
                _capsuleIcon(
                  session.paused
                      ? Icons.play_arrow_rounded
                      : Icons.pause_rounded,
                  session.paused ? tr('播放') : tr('暂停'),
                  session.ready
                      ? () {
                          setState(_wake);
                          session.togglePlayback();
                        }
                      : null,
                  iconSize: 26,
                  animated: true,
                ),
                _capsuleIcon(
                  Icons.skip_previous_rounded,
                  tr('上一集'),
                  session.hasPrevious
                      ? () {
                          setState(_wake);
                          unawaited(session.previous());
                        }
                      : null,
                ),
                _capsuleIcon(
                  Icons.skip_next_rounded,
                  tr('下一集'),
                  session.hasNextOrSeason
                      ? () {
                          setState(_wake);
                          unawaited(session.next());
                        }
                      : null,
                ),
              ]),
              const Spacer(),
              _capsule([
                PlayerControlText(
                  text: tr('选集'),
                  label: tr('选集'),
                  bold: true,
                  onPressed: () {
                    setState(_wake);
                    unawaited(_openEpisodes());
                  },
                ),
                if (widget.onFullscreen case final onFullscreen?)
                  _capsuleIcon(Icons.fullscreen_rounded, tr('全屏'), () {
                    setState(_wake);
                    onFullscreen();
                  }),
              ]),
            ],
          ),
          Row(
            spacing: 10,
            children: [
              _squareCard(
                icon: Icons.speed_rounded,
                label: tr('倍速'),
                value: speedLabel(session.speed),
                onTap: () =>
                    unawaited(_openSettings(PlaybackSettingsSection.speed)),
              ),
              _squareCard(
                icon: Icons.high_quality_rounded,
                label: tr('清晰度'),
                value: session.qualityLabel,
                onTap: () =>
                    unawaited(_openSettings(PlaybackSettingsSection.quality)),
              ),
              if (session.danmakuSupported)
                _squareCard(
                  icon: session.danmakuEnabled
                      ? Icons.subtitles_rounded
                      : Icons.subtitles_off_rounded,
                  label: tr('弹幕'),
                  value: session.danmakuEnabled ? tr('开') : tr('关'),
                  active: session.danmakuEnabled,
                  onTap: () => unawaited(
                    session.toggleDanmaku().catchError((Object _) {
                      _saveFailed();
                    }),
                  ),
                )
              else
                // 无弹幕时第三卡放画面比例：选集已在右胶囊，不重复。
                _squareCard(
                  icon: Icons.aspect_ratio_rounded,
                  label: tr('画面比例'),
                  value: session.videoFit.label,
                  onTap: () =>
                      unawaited(_openSettings(PlaybackSettingsSection.fit)),
                ),
              // 第四卡恒为设置：小窗在顶栏，不再重复放小窗卡。
              _squareCard(
                icon: Icons.settings_rounded,
                label: tr('设置'),
                value: tr('播放设置'),
                onTap: () => unawaited(_openSettings()),
              ),
            ],
          ),
          if (castSupported)
            Align(
              alignment: Alignment.centerLeft,
              child: Material(
                color: V3.glassCard,
                shape: const StadiumBorder(
                  side: BorderSide(color: V3.glassCardBorder),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => unawaited(startCast(context, session)),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 9,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 8,
                      children: [
                        const Icon(
                          Icons.cast_rounded,
                          size: 18,
                          color: Colors.white,
                        ),
                        Text(
                          tr('推送到其他设备'),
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
              ),
            ),
        ],
      ),
    );
  }

  Widget _capsule(List<Widget> children) =>
      PlayerGlassCapsule(children: children);

  Widget _capsuleIcon(
    IconData icon,
    String label,
    VoidCallback? onPressed, {
    double iconSize = 24,
    bool animated = false,
  }) => PlayerControlIcon(
    icon: icon,
    label: label,
    onPressed: onPressed,
    iconSize: iconSize,
    animated: animated,
  );

  Widget _squareCard({
    required IconData icon,
    required String label,
    required String value,
    required VoidCallback onTap,
    bool active = false,
  }) => Expanded(
    child: Material(
      color: Colors.white.withValues(alpha: .07),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: V3.glassCardBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 82,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 4,
            children: [
              Icon(icon, size: 24, color: active ? V3.switchOn : Colors.white),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: Colors.white.withValues(alpha: .55),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _header() {
    final session = _session;
    const shadow = [Shadow(color: Color(0x66000000), blurRadius: 2)];
    return Row(
      spacing: 2,
      children: [
        IconButton(
          onPressed: () => unawaited(Navigator.maybePop(context)),
          icon: const Icon(Icons.arrow_back_rounded),
          color: Colors.white,
          tooltip: tr('返回'),
          style: IconButton.styleFrom(
            fixedSize: const Size.square(48),
            backgroundColor: _v3 ? V3.circleButton : null,
            shape: _v3 ? const CircleBorder() : null,
          ),
        ),
        if (PlayerHomeButton.available(context)) const PlayerHomeButton(),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                session.detail.drama.title,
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
                session.episode.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: .78),
                  fontSize: 12,
                  shadows: shadow,
                ),
              ),
            ],
          ),
        ),
        FollowIcon(
          store: widget.store,
          drama: session.detail.drama,
          color: Colors.white,
          activeColor: _v3
              ? V3.switchOn
              : Theme.of(context).colorScheme.primaryFixedDim,
        ),
        if (widget.onMiniWindow case final onMiniWindow?)
          PlayerControlIcon(
            icon: Icons.picture_in_picture_alt_rounded,
            label: tr('小窗'),
            onPressed: onMiniWindow,
            size: 44,
            circled: _v3,
          ),
        if (!desktopPlatform) PlayerLockButton(locked: false, onPressed: _lock),
      ],
    );
  }

  Widget _seekBubble(double value) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: .5),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Text.rich(
      TextSpan(
        text: formatClock(Duration(milliseconds: value.round())),
        children: [
          TextSpan(
            text: ' / ${formatClock(_session.player.state.duration)}',
            style: TextStyle(color: Colors.white.withValues(alpha: .6)),
          ),
        ],
      ),
      style: const TextStyle(
        color: Colors.white,
        fontSize: 22,
        fontWeight: FontWeight.w700,
        fontFeatures: [FontFeature.tabularFigures()],
      ),
    ),
  );

  Widget _progress(BuildContext context) => RepaintBoundary(
    child: PlaybackProgressBuilder(
      player: _session.player,
      active: _chromeShown,
      builder: _progressBar,
    ),
  );

  Widget _progressBar(BuildContext context) {
    final session = _session;
    final state = session.player.state;
    final duration = state.duration;
    final seekable = session.ready && duration > Duration.zero;
    final max = duration.inMilliseconds > 0
        ? duration.inMilliseconds.toDouble()
        : 1.0;
    final position = (_seekValue ?? state.position.inMilliseconds.toDouble())
        .clamp(0.0, max);
    final dragging = _dragging;
    final colors = Theme.of(context).colorScheme;
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: dragging ? 6 : 3.5,
        padding: EdgeInsets.zero,
        activeTrackColor: _v3 ? V3.pillWhite : colors.primary,
        thumbColor: _v3 ? V3.pillWhite : colors.primary,
        inactiveTrackColor: Colors.white.withValues(alpha: .25),
        secondaryActiveTrackColor: Colors.white.withValues(alpha: .4),
        thumbShape: RoundSliderThumbShape(
          enabledThumbRadius: dragging ? 10 : (_v3 ? 9 : 6),
        ),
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
            _wake();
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
          },
        ),
      ),
    );
  }

  Widget _episodeStrip() {
    final drama = _session.detail.drama;
    final count = _session.detail.episodes.length;
    final status = _status(drama);
    return Material(
      color: Colors.white.withValues(alpha: .14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _openEpisodes,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 12, 0),
          child: Row(
            spacing: 8,
            children: [
              const Icon(
                Icons.view_list_rounded,
                size: 18,
                color: Colors.white,
              ),
              Text(
                tr('选集'),
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Expanded(
                child: Text(
                  tr('· {0}共 {1} 集', [status, count]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: .72),
                    fontSize: 14,
                  ),
                ),
              ),
              const Icon(
                Icons.keyboard_arrow_up_rounded,
                size: 20,
                color: Colors.white,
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
}

class _PagePhysics extends BouncingScrollPhysics {
  const _PagePhysics({super.parent});

  @override
  _PagePhysics applyTo(ScrollPhysics? ancestor) =>
      _PagePhysics(parent: buildParent(ancestor));

  @override
  SpringDescription get spring =>
      SpringDescription.withDampingRatio(mass: .5, stiffness: 400, ratio: 1);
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
          colors: [
            Color(top ? 0x8C000000 : 0xA6000000),
            const Color(0x00000000),
          ],
        ),
      ),
    ),
  );
}

class EpisodeSheet extends StatefulWidget {
  const EpisodeSheet({
    super.key,
    required this.session,
    required this.canDownload,
    required this.onDownload,
  });
  final PlaybackSession session;

  final bool canDownload;
  final ValueChanged<List<int>> onDownload;

  @override
  State<EpisodeSheet> createState() => _EpisodeSheetState();
}

class _EpisodeSheetState extends State<EpisodeSheet> {
  final _selected = <int>{};
  bool _selecting = false;
  bool _switchingSeason = false;
  String? _seasonFailure;

  PlaybackSession get _session => widget.session;

  void _select(bool selecting) => setState(() {
    _selecting = selecting;
    _selected.clear();
  });

  @override
  Widget build(BuildContext context) {
    final episodes = _session.detail.episodes;
    final all = _selected.length == episodes.length;
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _select(false);
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader(
            children: _selecting
                ? [
                    Expanded(
                      child: Text(
                        tr('已选 {0} 集', [_selected.length]),
                        style: sheetTitle,
                      ),
                    ),
                    TextButton(
                      onPressed: () => _select(false),
                      child: Text(tr('取消')),
                    ),
                    TextButton(
                      onPressed: () => setState(() {
                        all
                            ? _selected.clear()
                            : _selected.addAll(
                                List.generate(episodes.length, (i) => i),
                              );
                      }),
                      child: Text(all ? tr('取消全选') : tr('全选')),
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: V3.pillWhite,
                        foregroundColor: V3.onPillWhite,
                      ),
                      onPressed: _selected.isEmpty
                          ? null
                          : () {
                              final indexes = _selected.toList()..sort();
                              Navigator.pop(context);
                              widget.onDownload(indexes);
                            },
                      child: Text(tr('下载')),
                    ),
                  ]
                : [
                    Expanded(child: Text(tr('选集'), style: sheetTitle)),
                    if (widget.canDownload)
                      IconButton(
                        onPressed: () => _select(true),
                        icon: const Icon(Icons.download_rounded),
                        tooltip: tr('下载选集'),
                      ),
                    IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close_rounded),
                      tooltip: tr('关闭'),
                    ),
                  ],
          ),
          Expanded(
            child: ListenableBuilder(
              listenable: _session,
              builder: (context, _) => EpisodeGrid(
                header: _selecting
                    ? null
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_session.detail.playLines.length > 1)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                              child: _LineChips(
                                lines: _session.detail.playLines,
                                currentId: _session.detail.lineId,
                                onSelected: _session.switchLine,
                              ),
                            ),
                          if (_session.detail.seasons.length > 1) ...[
                            _seasonCapsules(),
                            if (_seasonFailure case final failure?)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  6,
                                  16,
                                  0,
                                ),
                                child: Text(
                                  failure,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Theme.of(context).colorScheme.error,
                                  ),
                                ),
                              ),
                          ],
                        ],
                      ),
                episodes: _session.detail.episodes,
                current: _session.index,
                selecting: _selecting,
                selected: _selected,
                touch: true,
                onSelectionChanged: () => setState(() {}),
                onPick: (index) {
                  Navigator.pop(context);
                  if (index != _session.index) {
                    unawaited(_session.play(index));
                  }
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 表头横滑季胶囊：点选在面板内直接换季，选集网格随会话通知
  /// 刷新为新季集数，不再关面板二次弹窗选季、选完再重开。
  /// 待上线季不可点；切换中禁用全部胶囊防连点。
  Widget _seasonCapsules() {
    final seasons = _session.detail.seasons;
    final playing = _session.detail.drama.id;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Row(
        children: [
          Text(
            tr('全季'),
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
                  for (final season in seasons)
                    _seasonCapsule(season, current: season.drama.id == playing),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _seasonCapsule(DramaSeason season, {required bool current}) {
    final enabled = !current && !season.upcoming && !_switchingSeason;
    return Opacity(
      opacity: season.upcoming || (_switchingSeason && !current) ? .45 : 1,
      child: Material(
        color: current ? V3.pillWhite : V3.glassCard,
        shape: StadiumBorder(
          side: BorderSide(
            color: current ? Colors.transparent : V3.glassCardBorder,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: enabled ? () => unawaited(_switchSeason(season)) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: V3.chipPaddingH,
              vertical: V3.chipPaddingV,
            ),
            child: Text(
              season.upcoming ? tr('{0} · 待上线', [season.label]) : season.label,
              style: TextStyle(
                fontSize: V3.fontChip,
                fontWeight: current ? FontWeight.w600 : FontWeight.w600,
                color: current ? V3.onPillWhite : V3.textPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _switchSeason(DramaSeason season) async {
    if (_switchingSeason || _session.switchingSeason) return;
    setState(() {
      _switchingSeason = true;
      _seasonFailure = null;
      _selected.clear();
    });
    final ok = await _session.playSeason(season);
    if (!mounted) return;
    setState(() {
      _switchingSeason = false;
      _seasonFailure = ok ? null : tr('{0}切换失败，请稍后重试', [season.label]);
    });
  }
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
