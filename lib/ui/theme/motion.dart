import 'dart:math' as math;

import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_scope.dart';
import '../widgets/page_background.dart';

/// SwiftUI `.spring(response:dampingFraction:)` as a Flutter [Curve].
/// Step response of a damped oscillator: mass 1, k = (2pi/response)^2,
/// c = 4pi*damping/response — the same conversion the Expo sources use.
class IOSSpringCurve extends Curve {
  const IOSSpringCurve(this.response, this.damping, {this.seconds = 0.65});

  final double response;
  final double damping;

  /// Real time the host animation runs; the curve evaluates the spring at
  /// t = input * seconds so overshoot matches the source feel.
  final double seconds;

  @override
  double transformInternal(double t) {
    if (t <= 0) return 0;
    if (t >= 1) return 1;
    final time = t * seconds;
    final omega = 2 * math.pi / response;
    final zeta = damping.clamp(0.05, 0.99);
    final omegaD = omega * math.sqrt(1 - zeta * zeta);
    final decay = math.exp(-zeta * omega * time);
    final value =
        1 -
        decay *
            (math.cos(omegaD * time) +
                (zeta * omega / omegaD) * math.sin(omegaD * time));
    return value;
  }
}

/// Wraps a spring curve and clamps its output to [0, 1] so a page slide
/// can never overshoot past its resting position and expose the window
/// background at the screen edge (the "black edge" during push/pop).
/// Overshoot is only kept where it cannot expose an edge (scale/opacity).
class ClampedCurve extends Curve {
  const ClampedCurve(this.parent);

  final Curve parent;

  @override
  double transformInternal(double t) => parent.transform(t).clamp(0.0, 1.0);
}

/// 路由转场进行中计数（>0 表示有页面正在滑入/滑出/被覆盖）。
/// 玻璃层（dock/迷你条/页眉 BackdropFilter）监听它：转场期间
/// 关闭实时采样模糊、改半透明底色，避免每帧对移动的 backdrop
/// 重采样——这是进入/返回掉帧与重影的主因之一。静止时恢复，
/// 观感不变。计数由 [TransitionFreeze] 维护。
final routeTransitionActive = ValueNotifier<int>(0);

abstract final class Motion {
  static const short = Duration(milliseconds: 150);
  static const medium = Duration(milliseconds: 250);
  static const long = Duration(milliseconds: 300);

  static const enter = Easing.emphasizedDecelerate;
  static const exit = Easing.emphasizedAccelerate;
  static const standard = Curves.easeInOutCubic;

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  static Duration of(BuildContext context, Duration duration) {
    if (reduced(context)) return Duration.zero;
    final scope = context.getInheritedWidgetOfExactType<AppScope>();
    if (scope?.television ?? false) {
      return duration > short ? short : duration;
    }
    return duration;
  }
}

class _FadeScalePageTransitionsBuilder extends PageTransitionsBuilder {
  const _FadeScalePageTransitionsBuilder();

  // 进入/返回同一速度：同为 350ms（iOS 导航转场量级）。
  // 原 400ms 在高刷屏上尾段位移极小、体感拖尾发卡，缩到
  // 350ms 跟手利落；曲线不变，进出镜像一致。
  static const _duration = Duration(milliseconds: 350);

  // 转场每帧都会重建 transitions：曲线/Tween 做成静态常量复用，
  // 并用 drive(CurveTween) 代替 CurvedAnimation——后者每帧新建
  // 还往父动画上挂 status listener 且从不释放，是进出卡顿与
  // 监听器累积的来源；drive 只是按值求值，不挂监听。
  // easeOutCubic 正反同曲线：进入快起慢落，返回时位移
  // x=1-easeOutCubic(1-s)=s^3 慢起快出，正好镜像、不爬尾。
  static final _enterCurve = CurveTween(curve: Curves.easeOutCubic);
  // 下层视差/变暗用对称曲线，进出镜像一致、同一手感。
  static final _secondaryCurve = CurveTween(curve: Curves.easeInOutCubic);
  static final _slideIn = Tween(begin: const Offset(1, 0), end: Offset.zero);
  static final _parallax = Tween(
    begin: Offset.zero,
    end: const Offset(-0.3, 0),
  );
  static final _noParallax = Tween(begin: Offset.zero, end: Offset.zero);

  @override
  Duration get transitionDuration => _duration;

  @override
  Duration get reverseTransitionDuration => _duration;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final reduced = Motion.reduced(context);
    Widget transition() {
      // 自定义背景时 scaffold 底色透明：每页垫同图同蒙版的不透明
      // 背景层，否则下层页面（如「我的」）会透过新页（如模块页）
      // 重叠显示。垫层与根背景同图同蒙版，观感不变、不闪白。
      final page = PageBackground(child: child);
      if (reduced) return page;
      final enter = animation.drive(_enterCurve);
      // iOS push: page slides in from the right; the page underneath
      // parallaxes left (-30% width) and dims, like
      // UINavigationController. The dim layer lives on the under-page
      // (driven by its secondaryAnimation), so the strip revealed
      // beside the incoming page is always the dimmed under-page,
      // never the window background.
      final secondary = secondaryAnimation.drive(_secondaryCurve);
      // 壳层（根路由 '/'，含底部导航+头顶）不做下层视差/变暗：
      // 详情走根导航推入时，整壳被 -30% 视差带着左移、导航跟着
      // 跳、还被变暗层压暗，返回再滑回来——就是导航跳/页面窜。
      // 壳层固定原位，详情从右侧滑入盖住、返回滑出露出，导航
      // 露出时还在原位置。其它下层页（详情→播放等）视差不变。
      final isShell = route.settings.name == Navigator.defaultRouteName;
      final dark = Theme.of(context).brightness == Brightness.dark;
      return SlideTransition(
        position: (isShell ? _noParallax : _parallax).animate(secondary),
        child: Stack(
          fit: StackFit.expand,
          children: [
            SlideTransition(
              position: _slideIn.animate(enter),
              // 流畅优化：整页 RepaintBoundary 缓存图层，转场只平移
              // 已栅格化的整页，不再每帧重画封面/头顶模糊/底栏玻璃；
              // 左缘改 0.5px 细线代替全高 BoxShadow 模糊（每帧重模糊
              // 整条边是进入/返回卡顿来源之一），观感仍是 iOS 细影。
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    left: BorderSide(
                      color: Color(dark ? 0x26000000 : 0x14000000),
                      width: 0.5,
                    ),
                  ),
                ),
                // 不再套整页 RepaintBoundary：SlideTransition 的
                // Transform 本身就是合成层，整页边界只多压一层
                // 全屏图层、且页内任何更新都触发整页重栅格。
                // 改用快照冻结（见 TransitionFreeze）：转场中
                // 整页栅格成一张静态图平移，动态内容（玻璃模糊、
                // 封面解码、进度刷新）全部停住，官方 Cupertino
                // 转场同款做法；平台视图自动回退活渲染。
                child: TransitionFreeze(
                  animation: animation,
                  secondaryAnimation: secondaryAnimation,
                  child: page,
                ),
              ),
            ),
            // Dimming for when this page is the under-page. Painted
            // above this page's own content but below the incoming
            // route (routes stack in order), exactly like iOS.
            // 变暗层改 FadeTransition 合成层透明度：不再每帧
            // AnimatedBuilder 重建全屏 ColoredBox。
            if (!isShell)
              Positioned.fill(
                child: IgnorePointer(
                  // 变暗改色值动画：FadeTransition 会引入全屏
                  // OpacityLayer 离屏渲染，一块纯色不值得付这个价；
                  // 官方 Cupertino 变暗同为改装饰色 alpha。
                  child: AnimatedBuilder(
                    animation: secondary,
                    builder: (context, _) => ColoredBox(
                      color: Color.fromARGB(
                        (0x29 * secondary.value).round(),
                        0,
                        0,
                        0,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    final tracked = transition();
    if (defaultTargetPlatform != TargetPlatform.android || reduced) {
      return tracked;
    }
    return _BackGesture(route: route, child: tracked);
  }
}

/// 转场期间把整页冻结成快照图平移：本页滑入/滑出或被上层
/// 覆盖（secondaryAnimation）时开启快照，动画结束恢复活渲染。
/// 这样转场每帧只合成两张静态图，下层页的玻璃模糊、图片解码、
/// 进度 setState 不再逐帧重栅格整页（重影/叠字的来源）。
/// SnapshotMode.permissive：含平台视图（视频 Surface）时自动
/// 回退活渲染，不黑屏。同时维护 [routeTransitionActive] 计数，
/// 让快照外的玻璃层（壳层 dock/迷你条）转场中降级。
class TransitionFreeze extends StatefulWidget {
  const TransitionFreeze({
    super.key,
    required this.animation,
    required this.secondaryAnimation,
    required this.child,
  });

  final Animation<double> animation;
  final Animation<double> secondaryAnimation;
  final Widget child;

  @override
  State<TransitionFreeze> createState() => TransitionFreezeState();
}

class TransitionFreezeState extends State<TransitionFreeze> {
  final _controller = SnapshotController();
  var _counted = false;

  bool get _animating =>
      widget.animation.isAnimating || widget.secondaryAnimation.isAnimating;

  @override
  void initState() {
    super.initState();
    widget.animation.addStatusListener(_sync);
    widget.secondaryAnimation.addStatusListener(_sync);
    _sync(widget.animation.status);
  }

  @override
  void dispose() {
    widget.animation.removeStatusListener(_sync);
    widget.secondaryAnimation.removeStatusListener(_sync);
    if (_counted) {
      _counted = false;
      routeTransitionActive.value--;
    }
    _controller.dispose();
    super.dispose();
  }

  void _sync(AnimationStatus _) {
    final animating = _animating;
    _controller.allowSnapshotting = animating;
    if (animating && !_counted) {
      _counted = true;
      routeTransitionActive.value++;
    } else if (!animating && _counted) {
      _counted = false;
      routeTransitionActive.value--;
    }
  }

  @override
  Widget build(BuildContext context) {
    return SnapshotWidget(
      controller: _controller,
      mode: SnapshotMode.permissive,
      child: widget.child,
    );
  }
}

enum _BackGestureSource { none, predictive, edge }

/// iOS-style return gesture for Android: the page itself slides right
/// full-bleed following the finger (route animation driven directly),
/// the under-page parallaxes back and un-dims. No scaling into a card,
/// no rounded-corner preview, no black backdrop -- the revealed strip
/// is always the under-page. Both the system predictive-back gesture
/// and an in-app left-edge swipe drive the same route animation.
class _BackGesture extends StatefulWidget {
  const _BackGesture({required this.route, required this.child});
  final PageRoute<dynamic> route;
  final Widget child;

  @override
  State<_BackGesture> createState() => _BackGestureState();
}

class _BackGestureState extends State<_BackGesture>
    with WidgetsBindingObserver {
  var _source = _BackGestureSource.none;
  var _committed = false;

  late final _recognizer = HorizontalDragGestureRecognizer(debugOwner: this)
    ..onStart = _edgeStart
    ..onUpdate = _edgeUpdate
    ..onEnd = _edgeEnd
    ..onCancel = _edgeCancel;

  PageRoute<dynamic> get _route => widget.route;
  bool get _active => _source != _BackGestureSource.none;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _recognizer.dispose();
    if (_active && !_committed) {
      final navigator = _route.navigator;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (navigator?.mounted ?? false) navigator!.didStopUserGesture();
      });
    }
    super.dispose();
  }

  bool get _canPop {
    final route = _route;
    final navigator = route.navigator;
    return navigator != null &&
        !navigator.userGestureInProgress &&
        route.isCurrent &&
        !route.isFirst &&
        !route.fullscreenDialog &&
        !route.willHandlePopInternally &&
        route.popDisposition != RoutePopDisposition.doNotPop;
  }

  bool _start(_BackGestureSource source) {
    if (_active || !_canPop) return false;
    _route.navigator!.didStartUserGesture();
    _source = source;
    _committed = false;
    return true;
  }

  /// Drive the route transition itself: 1 = page fully in, 0 = gone.
  /// The slide, parallax and dim all follow from this one value.
  void _drive(double value) {
    if (!_active || _committed) return;
    _route.handleUpdateBackGestureProgress(progress: value.clamp(0.001, 1.0));
  }

  void _finish({required bool animateForward}) {
    if (!_active || _committed) return;
    _committed = true;
    final navigator = _route.navigator!;
    final animation = _route.animation;
    if (animateForward) {
      // Route forwards its controller back to 1 and stops the user
      // gesture when the animation settles.
      _route.handleCancelBackGesture();
      _source = _BackGestureSource.none;
      return;
    }
    navigator.pop();
    _source = _BackGestureSource.none;
    if (animation == null || !animation.isAnimating) {
      navigator.didStopUserGesture();
      return;
    }
    late final AnimationStatusListener closed;
    closed = (status) {
      if (status.isAnimating) return;
      animation.removeStatusListener(closed);
      navigator.didStopUserGesture();
    };
    animation.addStatusListener(closed);
  }

  // System predictive back: progress 0..1 over the swipe. Map it onto
  // the route animation so the page slides right full-bleed instead
  // of shrinking into a card over a black backdrop.
  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    if (backEvent.isButtonEvent) return false;
    if (_active && !_committed) {
      _source = _BackGestureSource.predictive;
      _drive(1 - 0.9 * backEvent.progress);
      return true;
    }
    if (!_start(_BackGestureSource.predictive)) return false;
    _drive(1 - 0.9 * backEvent.progress);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    if (_source == _BackGestureSource.predictive) {
      _drive(1 - 0.9 * backEvent.progress);
    }
  }

  @override
  void handleCancelBackGesture() {
    if (_source == _BackGestureSource.predictive) {
      _finish(animateForward: true);
    }
  }

  @override
  void handleCommitBackGesture() {
    if (_source == _BackGestureSource.predictive) {
      _finish(animateForward: false);
    }
  }

  // In-app left-edge swipe (button-navigation devices): same drive.
  void _edgeStart(DragStartDetails details) {
    _start(_BackGestureSource.edge);
  }

  void _edgeUpdate(DragUpdateDetails details) {
    if (_source != _BackGestureSource.edge) return;
    final width = context.size?.width ?? 0;
    if (width <= 0) return;
    final value = _route.animation?.value ?? 1;
    _drive(value - (details.primaryDelta ?? 0) / width);
  }

  void _edgeEnd(DragEndDetails details) {
    if (_source != _BackGestureSource.edge) return;
    final width = context.size?.width ?? 1;
    final velocity = (details.primaryVelocity ?? 0) / width;
    final value = _route.animation?.value ?? 1;
    // iOS rule: a firm rightward fling pops; otherwise position wins.
    final animateForward = velocity.abs() >= 1 ? velocity <= 0 : value > 0.5;
    _finish(animateForward: animateForward);
  }

  void _edgeCancel() {
    if (_source != _BackGestureSource.edge) return;
    _finish(animateForward: (_route.animation?.value ?? 1) > 0.5);
  }

  void _pointerDown(PointerDownEvent event) {
    if (!_active && _canPop) _recognizer.addPointer(event);
  }

  @override
  Widget build(BuildContext context) {
    final dragAreaWidth = math.max(20.0, MediaQuery.paddingOf(context).left);
    return Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        Positioned(
          left: 0,
          width: dragAreaWidth,
          top: 0,
          bottom: 0,
          child: Listener(
            onPointerDown: _pointerDown,
            behavior: HitTestBehavior.translucent,
          ),
        ),
      ],
    );
  }
}

class _FadePageTransitionsBuilder extends PageTransitionsBuilder {
  const _FadePageTransitionsBuilder();

  @override
  Duration get transitionDuration => Motion.short;

  @override
  Duration get reverseTransitionDuration => Motion.short;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final page = PageBackground(child: child);
    if (Motion.reduced(context)) return page;
    return FadeTransition(
      opacity: animation.drive(CurveTween(curve: Motion.standard)),
      child: page,
    );
  }
}

PageTransitionsTheme pageTransitions({required bool television}) {
  if (television) {
    const fade = _FadePageTransitionsBuilder();
    return const PageTransitionsTheme(
      builders: {
        TargetPlatform.android: fade,
        TargetPlatform.iOS: fade,
        TargetPlatform.macOS: fade,
        TargetPlatform.windows: fade,
        TargetPlatform.linux: fade,
        TargetPlatform.fuchsia: fade,
      },
    );
  }
  const scale = _FadeScalePageTransitionsBuilder();
  return const PageTransitionsTheme(
    builders: {
      TargetPlatform.android: scale,
      TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
      TargetPlatform.macOS: CupertinoPageTransitionsBuilder(),
      TargetPlatform.windows: scale,
      TargetPlatform.linux: scale,
      TargetPlatform.fuchsia: scale,
    },
  );
}
