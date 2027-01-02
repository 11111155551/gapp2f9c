import 'package:flutter/material.dart';

import '../../page_animation.dart';

// Adapted from LimbusCalc's lib/shell/page_transition.dart (GPL-3.0).

abstract final class PageMotion {
  static const Duration entranceDuration = Duration(milliseconds: 180);
  static const Curve entranceCurve = Curves.easeOutCubic;

  static const double entranceDistance = 12;

  static const Duration nonlinearDuration = Duration(milliseconds: 320);
  static const Curve nonlinearCurve = Curves.easeInOutCubic;

  static const Duration railIndicatorDuration = Duration(milliseconds: 380);
  static const Curve railIndicatorCurve = Curves.easeInOutCubic;

  static Duration durationFor(PageAnimation mode) =>
      mode == PageAnimation.nonlinear ? nonlinearDuration : entranceDuration;
}

class PageAnimationScope extends InheritedWidget {
  const PageAnimationScope({
    super.key,
    required this.animation,
    required super.child,
  });

  final PageAnimation animation;

  static PageAnimation of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<PageAnimationScope>()
          ?.animation ??
      PageAnimation.defaultMode;

  @override
  bool updateShouldNotify(PageAnimationScope oldWidget) =>
      oldWidget.animation != animation;
}

class _Motion {
  const _Motion(this.index, this.from, this.to);

  final int index;
  final double from;
  final double to;

  double at(double t) => from + (to - from) * t;
}

class AnimatedPageStack extends StatefulWidget {
  const AnimatedPageStack({
    super.key,
    required this.index,
    required this.animation,
    required this.children,
    this.keepAlive = true,
    this.fullWidthSlide = false,
    this.fadeLeadingEdge = false,
    this.directionOrder,
  });

  final int index;
  final PageAnimation animation;
  final List<Widget> children;

  final bool keepAlive;
  final bool fullWidthSlide;
  final bool fadeLeadingEdge;

  /// 每个子页的方向次序（短剧/漫画/动漫左右次序与枚举顺序不同，
  /// 按此算滑动方向才不反）。null 时用子页下标。
  final List<int>? directionOrder;

  @override
  State<AnimatedPageStack> createState() => _AnimatedPageStackState();
}

class _AnimatedPageStackState extends State<AnimatedPageStack>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: PageMotion.durationFor(widget.animation),
    value: 1,
  )..addStatusListener(_onStatus);

  double _direction = 1;

  _Motion? _incoming;
  _Motion? _outgoing;

  Curve get _slideCurve => widget.animation == PageAnimation.nonlinear
      ? PageMotion.nonlinearCurve
      : PageMotion.entranceCurve;

  double get _t => _slideCurve.transform(_controller.value);

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && _outgoing != null) {
      setState(() => _outgoing = null);
    }
  }

  @override
  void didUpdateWidget(AnimatedPageStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation ||
        oldWidget.fullWidthSlide != widget.fullWidthSlide) {
      _incoming = _outgoing = null;
      _controller.value = 1;
    }
    if (oldWidget.index == widget.index) return;
    final next = widget.index;
    int orderOf(int i) =>
        widget.directionOrder != null && i < widget.directionOrder!.length
        ? widget.directionOrder![i]
        : i;
    _direction = orderOf(next) > orderOf(oldWidget.index) ? 1 : -1;

    switch (widget.animation) {
      case PageAnimation.none:
        _incoming = _outgoing = null;
        _controller.value = 1;
        return;
      case PageAnimation.fadeSlide when widget.fullWidthSlide:
        _retargetSlide(oldWidget.index, next);
        _controller.duration = PageMotion.entranceDuration;
      case PageAnimation.fadeSlide || PageAnimation.fade:
        // 界面精修：切分区不再硬切。旧页保留可见淡出，新页淡入，
        // 页面内容不左右位移（来回切换不晃），只动 Opacity，
        // 动感只留底部水滴胶囊，连切可打断。
        _incoming = _Motion(next, 0, 0);
        _outgoing = _Motion(oldWidget.index, 0, 0);
        _controller.duration = const Duration(
          milliseconds: 120,
        ); // 左右切换流畅：120ms 只 Opacity，不缩放整页
      case PageAnimation.nonlinear:
        _retargetSlide(oldWidget.index, next);
        _controller.duration = PageMotion.nonlinearDuration;
    }
    _controller.forward(from: _controller.isAnimating ? 0.35 : 0);
  }

  void _retargetSlide(int previous, int next) {
    final visible = <int, double>{};
    if (_controller.isAnimating && _incoming != null) {
      visible[_incoming!.index] = _incoming!.at(_t);
      if (_outgoing case final out?) visible[out.index] = out.at(_t);
    } else {
      visible[previous] = 0;
    }
    int? leaving;
    for (final MapEntry(key: i, value: x) in visible.entries) {
      if (i == next) continue;
      if (leaving == null || x.abs() < visible[leaving]!.abs()) leaving = i;
    }
    final direction = leaving == null || next > leaving ? 1.0 : -1.0;
    _incoming = _Motion(next, visible[next] ?? direction, 0);
    _outgoing = leaving == null
        ? null
        : _Motion(leaving, visible[leaving]!, -direction);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          for (final (i, child) in widget.children.indexed)
            _PageSlot(
              active: i == widget.index,
              visible: i == widget.index || i == _outgoing?.index,
              child: _SlotTransition(
                animation: _controller,
                slideCurve: _slideCurve,
                motion: switch (i) {
                  _ when _incoming?.index == i => _incoming,
                  _ when _outgoing?.index == i => _outgoing,
                  _ => null,
                },
                entering: i == widget.index && _incoming == null,
                softEntering:
                    i == widget.index &&
                    _incoming?.index == i &&
                    widget.animation != PageAnimation.nonlinear &&
                    !widget.fullWidthSlide,
                softLeaving:
                    i == _outgoing?.index &&
                    widget.animation != PageAnimation.nonlinear &&
                    !widget.fullWidthSlide,
                mode: widget.animation,
                direction: _direction,
                distance: widget.keepAlive ? PageMotion.entranceDistance : 12,
                child:
                    widget.keepAlive ||
                        i == widget.index ||
                        i == _outgoing?.index
                    ? child
                    : const SizedBox.shrink(),
              ),
            ),
          if (widget.fadeLeadingEdge && _outgoing != null)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: 32,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        Theme.of(context).scaffoldBackgroundColor,
                        Theme.of(context).scaffoldBackgroundColor.withAlpha(0),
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
}

class _PageSlot extends StatelessWidget {
  const _PageSlot({
    required this.active,
    required this.visible,
    required this.child,
  });

  final bool active;
  final bool visible;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Offstage(
      offstage: !visible,
      child: TickerMode(
        enabled: active,
        child: ExcludeFocus(
          excluding: !active,
          child: ExcludeSemantics(
            excluding: !active,
            child: IgnorePointer(ignoring: !active, child: child),
          ),
        ),
      ),
    );
  }
}

class _SlotTransition extends AnimatedWidget {
  const _SlotTransition({
    required Animation<double> animation,
    required this.motion,
    required this.slideCurve,
    required this.entering,
    this.softEntering = false,
    this.softLeaving = false,
    required this.mode,
    required this.direction,
    required this.distance,
    required this.child,
  }) : super(listenable: animation);

  final _Motion? motion;
  final Curve slideCurve;

  final bool entering;
  final bool softEntering;
  final bool softLeaving;
  final PageAnimation mode;
  final double direction;
  final double distance;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final value = (listenable as Animation<double>).value;
    // 页面内容不做左右位移：此前新页轻移 16px、旧页反向轻移
    // 12px，来回点导航时整页左右晃动不丝滑。现在手机端切换
    // 只交叉淡入淡出，动感只留底部水滴胶囊；整页滑动仅保留
    // 用户自选的非线性模式与窗口形态的 fullWidthSlide（fraction）。
    var fraction = 0.0;
    if (motion case final m?) {
      fraction = m.at(slideCurve.transform(value));
    }
    // 切分区柔和过渡：新页淡入（0.25->1，避免顶部半透明蒙版
    // 第一帧过淡透出下层），旧页同步淡出。只 Opacity，
    // RepaintBoundary 缓存整页图层，低端机不掉帧。
    var opacity = 1.0;
    if (softEntering) {
      final t = PageMotion.entranceCurve.transform(value);
      opacity = 0.25 + 0.75 * t;
      // 不缩放整页：Transform.scale 每帧重栅格化整页，左右切换掉帧。
    } else if (softLeaving) {
      final t = PageMotion.entranceCurve.transform(value);
      opacity = 1 - t;
    }
    // 静止页不套 Opacity/Transform/RepaintBoundary：少三层全屏
    // 合成层，滚动与转场时 GPU 不用多合成一遍整页。
    if (opacity >= 1 && fraction == 0) return child;
    return Opacity(
      opacity: opacity.clamp(0.0, 1.0),
      child: FractionalTranslation(
        translation: Offset(fraction, 0),
        child: RepaintBoundary(child: child),
      ),
    );
  }
}
