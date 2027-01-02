import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../theme/motion.dart';
import '../../theme/stringers_tokens.dart';

/// Flutter ports of Stringers motions. Every parameter below was read from
/// the published Expo source at `https://stringers.io/motion/code/expo/SLUG.tsx`
/// (see CHANGES.md for the per-motion source URL). Colours are neutral iOS
/// colours only: no rainbow, no aurora, no decorative gradients.

/// Spring presets lifted from the Stringers sources.
abstract final class StringersSprings {
  /// shared-element-card-expand PRESS 0.22/0.80.
  static const press = IOSSpringCurve(0.22, 0.80, seconds: 0.34);

  /// contextual-quick-action-popover pop 0.36/0.80.
  static const pop = IOSSpringCurve(0.36, 0.80, seconds: 0.52);

  /// gooey-search-bar lead edge 0.34/0.80.
  static const gooeyLead = IOSSpringCurve(0.34, 0.80, seconds: 0.5);

  /// living-posters-carousel headline 0.80/0.85.
  static const posterIn = IOSSpringCurve(0.80, 0.85, seconds: 1.1);
}

bool _reduced(BuildContext context) => Motion.reduced(context);

/// iOS press feedback (HIG): opacity dip + slight scale on the
/// shared-element press spring (response 0.22/0.80, from
/// shared-element-card-expand). No Material ink ripple, no expanding
/// water ripple: the touch-ripple-scene-transition source was read, but
/// its diffusion effect is not iOS behaviour and is intentionally not
/// reproduced. Gestures pass through; this only observes pointers.
class RipplePressable extends StatefulWidget {
  const RipplePressable({
    super.key,
    required this.child,
    this.radius = StringersTokens.radiusThumb,
    this.enabled = true,
  });

  final Widget child;
  final double radius;
  final bool enabled;

  @override
  State<RipplePressable> createState() => _RipplePressableState();
}

class _RipplePressableState extends State<RipplePressable> {
  bool _down = false;

  void _set(bool down) {
    if (!widget.enabled || _down == down) return;
    setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) {
    final reduced = _reduced(context);
    final pressed = _down && widget.enabled;
    return Listener(
      onPointerDown: (_) => _set(true),
      onPointerUp: (_) => _set(false),
      onPointerCancel: (_) => _set(false),
      child: AnimatedScale(
        scale: pressed && !reduced ? 0.97 : 1,
        duration: reduced ? Duration.zero : const Duration(milliseconds: 340),
        curve: StringersSprings.press,
        child: AnimatedOpacity(
          opacity: pressed ? 0.82 : 1,
          duration: reduced ? Duration.zero : const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(widget.radius),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// metallic-glare-sweep: a soft strip of light sweeps the surface every
/// 3.6s (source loop period). Neutral white only, very low alpha.
class GlareSweep extends StatefulWidget {
  const GlareSweep({super.key, required this.child, this.radius = 0});

  final Widget child;
  final double radius;

  @override
  State<GlareSweep> createState() => _GlareSweepState();
}

class _GlareSweepState extends State<GlareSweep>
    with SingleTickerProviderStateMixin {
  // 只在扫光窗口（约 1.44s）跑动画，静默期用 Timer 等待，
  // 不常驻占用 120Hz 帧调度；视觉周期仍约 3.6s。
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1440),
  );
  Timer? _timer;
  bool _running = false;

  void _schedule() {
    if (_running || !mounted || _reduced(context)) return;
    _running = true;
    _timer = Timer(const Duration(milliseconds: 1260), () {
      if (!mounted || _reduced(context)) {
        _running = false;
        return;
      }
      _controller.forward(from: 0).whenComplete(() {
        _running = false;
        _timer = Timer(const Duration(milliseconds: 900), _schedule);
      });
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduced(context)) {
      _timer?.cancel();
      _controller.stop();
      _running = false;
    } else {
      _schedule();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_reduced(context)) return widget.child;
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          widget.child,
          // 反光层独立 RepaintBoundary：3.6s 循环只重绘这一层，
          // 不连带整张大框封面/整页图层每帧重栅格化。
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, _) =>
                      CustomPaint(painter: _GlarePainter(_controller.value)),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _GlarePainter extends CustomPainter {
  _GlarePainter(this.phase);
  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    // Sweep occupies the middle of the loop, rest is quiet.
    final t = phase.clamp(0.0, 1.0);
    if (t <= 0 || t >= 1) return;
    final x = -size.width * 0.4 + t * size.width * 1.8;
    final rect = Rect.fromLTWH(x, 0, size.width * 0.45, size.height);
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.rotate(-0.32);
    canvas.translate(-size.width / 2, -size.height / 2);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          colors: [Color(0x00FFFFFF), Color(0x2EFFFFFF), Color(0x00FFFFFF)],
        ).createShader(rect),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GlarePainter old) => old.phase != phase;
}

/// living-posters-carousel entrance: staggered spring rise
/// (title delay 100ms, sub 180ms, CTA 260ms in the source; here a single
/// element with a configurable delay, spring 0.80/0.85).
class PosterEntrance extends StatefulWidget {
  const PosterEntrance({
    super.key,
    required this.child,
    this.delay = Duration.zero,
  });

  final Widget child;
  final Duration delay;

  @override
  State<PosterEntrance> createState() => _PosterEntranceState();
}

class _PosterEntranceState extends State<PosterEntrance>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );
  Timer? _timer;
  late final _animation = CurvedAnimation(
    parent: _controller,
    curve: StringersSprings.posterIn,
  );

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.delay, () {
      if (mounted && !_reduced(context)) _controller.forward();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _animation.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_reduced(context)) return widget.child;
    final animation = _animation;
    return AnimatedBuilder(
      animation: animation,
      builder: (context, child) {
        final v = animation.value;
        return Opacity(
          opacity: v.clamp(0.0, 1.0),
          child: Transform.translate(
            offset: Offset(0, 18 * (1 - v)),
            child: child,
          ),
        );
      },
      child: widget.child,
    );
  }
}

/// heart-particle-spray-burst: 26 particles fan upward with drag 3.3,
/// gravity and sway (source constants), plus an expanding ring.
/// Fires when [trigger] flips to true. Neutral red hearts/dots only.
class HeartBurst extends StatefulWidget {
  const HeartBurst({super.key, required this.child, required this.trigger});

  final Widget child;
  final bool trigger;

  @override
  State<HeartBurst> createState() => _HeartBurstState();
}

class _HeartBurstState extends State<HeartBurst>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  @override
  void didUpdateWidget(HeartBurst oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.trigger && !oldWidget.trigger && !_reduced(context)) {
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.center,
      children: [
        widget.child,
        Positioned.fill(
          child: IgnorePointer(
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                if (!_controller.isAnimating) return const SizedBox.shrink();
                return CustomPaint(
                  painter: _HeartBurstPainter(_controller.value),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _HeartBurstPainter extends CustomPainter {
  _HeartBurstPainter(this.t);
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final age = t * 1.1; // seconds
    // Expanding ring.
    final ringR = 10 + age * 46;
    canvas.drawCircle(
      center,
      ringR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..color = StringersTokens.accent.withValues(
          alpha: (0.45 * math.exp(-age * 3)).clamp(0, 0.45),
        ),
    );
    // 26 seeded particles, drag 3.3, gravity, sway — source model.
    const count = 26;
    const drag = 3.3;
    final random = math.Random(137);
    for (var i = 0; i < count; i++) {
      final angle = -math.pi / 2 + (random.nextDouble() - 0.5) * 1.9;
      final speed = 60 + random.nextDouble() * 90;
      final vx = math.cos(angle) * speed;
      final vy = math.sin(angle) * speed;
      final swayA = 2 + random.nextDouble() * 5;
      final swayF = 4 + random.nextDouble() * 4;
      final swayP = random.nextDouble() * math.pi * 2;
      final e = 1 - math.exp(-drag * age);
      var x = vx / drag * e;
      final y = vy / drag * e + 150 * (age / drag - e / (drag * drag));
      x += math.sin(age * swayF + swayP) * swayA * (age / 0.8).clamp(0, 1);
      final fade = (1 - t).clamp(0.0, 1.0);
      final r = (i.isEven ? 3.2 : 2.0) * (1 - t * 0.5);
      canvas.drawCircle(
        center + Offset(x, y),
        r,
        Paint()..color = StringersTokens.accent.withValues(alpha: 0.85 * fade),
      );
    }
  }

  @override
  bool shouldRepaint(_HeartBurstPainter old) => old.t != t;
}

/// concentric-pulse-ring-morph / dynamic-island-drip-refresh indicator:
/// rings pulse outward with the source timing (flip duration 0.42s,
/// per-ring delay 0.085s). Neutral accent on a soft disc.
class ConcentricPulse extends StatefulWidget {
  const ConcentricPulse({super.key, this.size = 40, this.progress});

  final double size;

  /// 0..1 pull progress; null means refreshing (loops).
  final double? progress;

  @override
  State<ConcentricPulse> createState() => _ConcentricPulseState();
}

class _ConcentricPulseState extends State<ConcentricPulse>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1260),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.progress == null && !_reduced(context)) {
      if (!_controller.isAnimating) _controller.repeat();
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return SizedBox.square(
      dimension: widget.size,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) => CustomPaint(
          painter: _PulsePainter(
            phase: widget.progress ?? _controller.value,
            refreshing: widget.progress == null,
            dark: dark,
          ),
        ),
      ),
    );
  }
}

class _PulsePainter extends CustomPainter {
  _PulsePainter({
    required this.phase,
    required this.refreshing,
    required this.dark,
  });

  final double phase;
  final bool refreshing;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final maxR = size.width / 2;
    // Soft disc behind, like the island drop settling into a pill.
    canvas.drawCircle(
      center,
      maxR * 0.92,
      Paint()
        ..color =
            (dark ? StringersTokens.darkPanel : StringersTokens.lightGround)
                .withValues(alpha: 0.92),
    );
    canvas.drawCircle(
      center,
      maxR * 0.92,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..color = StringersTokens.hairline(
          dark ? Brightness.dark : Brightness.light,
        ),
    );
    for (var i = 0; i < 3; i++) {
      final local = refreshing
          ? ((phase * 1.26 - i * 0.085) / 0.42) % 1.0
          : (phase - i * 0.18).clamp(0.0, 1.0);
      if (local <= 0) continue;
      final eased = 1 - math.pow(1 - local, 3).toDouble();
      final r = maxR * (0.18 + 0.62 * eased);
      canvas.drawCircle(
        center,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = StringersTokens.accent.withValues(
            alpha: (0.9 * (1 - eased * 0.75)).clamp(0, 0.9),
          ),
      );
    }
    canvas.drawCircle(
      center,
      maxR * 0.14,
      Paint()..color = StringersTokens.accent,
    );
  }

  @override
  bool shouldRepaint(_PulsePainter old) =>
      old.phase != phase || old.refreshing != refreshing || old.dark != dark;
}
