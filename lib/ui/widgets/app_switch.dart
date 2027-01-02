import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../switch_style.dart';

/// 全 App 统一开关：52×32 与原 Material Switch 同量级，
/// 点击区域 52×44 不小于原开关。样式由 switchStyle 全局决定，
/// 默认经典昼夜（开=天亮太阳云朵，关=夜晚月亮星星）。
/// 动画只驱动一个 0..1 的 t 值走 CustomPainter，
/// 不建图层、不跑无限动画，滚动列表里不掉帧。
class AppSwitch extends StatefulWidget {
  const AppSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.styleOverride,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;

  /// 设置页样式列表预览用：强制某种样式，不跟全局走。
  final SwitchStyle? styleOverride;

  @override
  State<AppSwitch> createState() => _AppSwitchState();
}

class _AppSwitchState extends State<AppSwitch>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 320),
    value: widget.value ? 1 : 0,
  );
  bool _pressed = false;

  @override
  void didUpdateWidget(AppSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) {
      _controller.animateTo(widget.value ? 1 : 0, curve: Curves.easeOutBack);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _toggle() {
    if (widget.onChanged == null) return;
    HapticFeedback.selectionClick();
    widget.onChanged!(!widget.value);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onChanged != null;
    return ValueListenableBuilder<SwitchStyle>(
      valueListenable: switchStyle,
      builder: (context, globalStyle, _) {
        final style = widget.styleOverride ?? globalStyle;
        if (style == SwitchStyle.native) {
          return SizedBox(
            width: 52,
            height: 44,
            child: Center(
              child: Switch(value: widget.value, onChanged: widget.onChanged),
            ),
          );
        }
        final accent = Theme.of(context).colorScheme.primary;
        final dark = Theme.of(context).brightness == Brightness.dark;
        return Semantics(
          toggled: widget.value,
          enabled: enabled,
          button: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? _toggle : null,
            onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
            onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
            onTapCancel: enabled
                ? () => setState(() => _pressed = false)
                : null,
            child: SizedBox(
              width: 52,
              height: 44,
              child: Center(
                child: RepaintBoundary(
                  child: AnimatedBuilder(
                    animation: _controller,
                    builder: (context, _) => CustomPaint(
                      size: const Size(52, 32),
                      painter: _SwitchPainter(
                        style: style,
                        t: _controller.value.clamp(-0.12, 1.12),
                        accent: accent,
                        dark: dark,
                        pressed: _pressed,
                        enabled: enabled,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SwitchPainter extends CustomPainter {
  const _SwitchPainter({
    required this.style,
    required this.t,
    required this.accent,
    required this.dark,
    required this.pressed,
    required this.enabled,
  });

  final SwitchStyle style;
  final double t;
  final Color accent;
  final bool dark;
  final bool pressed;
  final bool enabled;

  static const _stars = [
    Offset(9, 9),
    Offset(16, 20),
    Offset(24, 8),
    Offset(33, 17),
    Offset(42, 10),
  ];

  double get tc => t.clamp(0.0, 1.0);

  Color _mix(Color a, Color b, [double? amount]) =>
      Color.lerp(a, b, (amount ?? t).clamp(0.0, 1.0))!;

  @override
  void paint(Canvas canvas, Size size) {
    if (!enabled) {
      canvas.saveLayer(
        Offset.zero & size,
        Paint()..color = Colors.white.withValues(alpha: 0.45),
      );
    } else {
      canvas.save();
    }
    final sink = pressed && style == SwitchStyle.press3d ? 2.0 : 0.0;
    canvas.translate(0, sink);
    final track = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, 0, size.width, size.height),
      const Radius.circular(16),
    );
    final knobX = 16 + 20 * t;
    final knobY = style == SwitchStyle.sunriseSunset
        ? 16 - 2 * math.sin(t * math.pi)
        : 16.0;

    switch (style) {
      case SwitchStyle.classicDayNight:
      case SwitchStyle.weatherDayNight:
      case SwitchStyle.sunriseSunset:
      case SwitchStyle.minimalDayNight:
        _paintDayNight(canvas, track, knobX, knobY);
      case SwitchStyle.glassJelly:
        _paintGlass(canvas, track, knobX);
      case SwitchStyle.starryNeon:
        _paintStarry(canvas, track, knobX);
      case SwitchStyle.press3d:
        _paintPress(canvas, track, knobX);
      case SwitchStyle.auroraLiquid:
        _paintAurora(canvas, track, knobX);
      case SwitchStyle.elastic:
      case SwitchStyle.shine:
      case SwitchStyle.iconMorph:
      case SwitchStyle.liquid:
        _paintClassic(canvas, track, knobX);
      case SwitchStyle.native:
        break;
    }
    canvas.restore();
  }

  /// 光晕用径向渐变代替模糊：逐帧零 maskFilter 开销。
  void _glow(Canvas canvas, Offset center, double radius, Color color) {
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = RadialGradient(
          colors: [color, color.withValues(alpha: 0)],
        ).createShader(Rect.fromCircle(center: center, radius: radius)),
    );
  }

  void _trackGradient(Canvas canvas, RRect track, List<Color> colors) {
    canvas.drawRRect(
      track,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: colors,
        ).createShader(track.outerRect),
    );
  }

  void _paintStars(Canvas canvas, double opacity) {
    if (opacity <= 0) return;
    final paint = Paint()..color = Colors.white.withValues(alpha: opacity);
    for (var i = 0; i < _stars.length; i++) {
      canvas.drawCircle(_stars[i], i.isEven ? 1.3 : 1.0, paint);
    }
  }

  void _paintCloud(Canvas canvas, Offset center, double scale, double a) {
    if (a <= 0) return;
    final paint = Paint()..color = Colors.white.withValues(alpha: a);
    canvas.drawOval(
      Rect.fromCenter(center: center, width: 18 * scale, height: 7 * scale),
      paint,
    );
    canvas.drawCircle(
      center + Offset(-3 * scale, -2.5 * scale),
      4.2 * scale,
      paint,
    );
    canvas.drawCircle(
      center + Offset(3.5 * scale, -2 * scale),
      3.4 * scale,
      paint,
    );
  }

  void _paintSunMoon(Canvas canvas, double x, double y) {
    // 月亮（关）：淡黄圆 + 深蓝影偏出月牙感。
    if (t < 1) {
      final moonAlpha = 1 - tc;
      canvas.drawCircle(
        Offset(x, y),
        13,
        Paint()
          ..shader = const RadialGradient(
            center: Alignment(-0.3, -0.3),
            colors: [Color(0xFFFDFDF5), Color(0xFFE8E6D5), Color(0xFFC9C6AE)],
          ).createShader(Rect.fromCircle(center: Offset(x, y), radius: 13))
          ..color = Colors.white.withValues(alpha: moonAlpha),
      );
      canvas.drawCircle(
        Offset(x + 5, y - 2),
        10.5,
        Paint()
          ..color = const Color(0xFF232C5E).withValues(alpha: 0.35 * moonAlpha),
      );
    }
    // 太阳（开）：金黄圆 + 光芒 + 主题色光晕。
    if (t > 0) {
      _glow(
        canvas,
        Offset(x, y),
        19,
        Color.lerp(
          accent,
          const Color(0xFFFFBE28),
          0.45,
        )!.withValues(alpha: 0.5 * tc),
      );
      final rayPaint = Paint()
        ..color = const Color(0xFFFFC83C).withValues(alpha: 0.85 * tc)
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round;
      for (var i = 0; i < 8; i++) {
        final angle = i * math.pi / 4 + t * 0.6;
        canvas.drawLine(
          Offset(x + 14.5 * math.cos(angle), y + 14.5 * math.sin(angle)),
          Offset(x + 17 * math.cos(angle), y + 17 * math.sin(angle)),
          rayPaint,
        );
      }
      canvas.drawCircle(
        Offset(x, y),
        13,
        Paint()
          ..shader = const RadialGradient(
            center: Alignment(-0.3, -0.3),
            colors: [Color(0xFFFFF6C9), Color(0xFFFFD93B), Color(0xFFFFB020)],
          ).createShader(Rect.fromCircle(center: Offset(x, y), radius: 13))
          ..color = Colors.white.withValues(alpha: tc),
      );
    }
  }

  void _paintDayNight(Canvas canvas, RRect track, double knobX, double knobY) {
    final minimal = style == SwitchStyle.minimalDayNight;
    final sunset = style == SwitchStyle.sunriseSunset;
    final nightTop = sunset ? const Color(0xFF1B1E4B) : const Color(0xFF131A3D);
    final nightBottom = sunset
        ? const Color(0xFF8A4460)
        : const Color(0xFF2E3870);
    final dayTop = Color.lerp(
      const Color(0xFF5DB9F5),
      accent,
      minimal ? 0.38 : 0.3,
    )!;
    final dayBottom = sunset
        ? const Color(0xFFFFB26B)
        : const Color(0xFFE3F5FF);
    _trackGradient(canvas, track, [
      _mix(nightTop, dayTop),
      _mix(nightBottom, dayBottom),
    ]);
    canvas.save();
    canvas.clipRRect(track);
    _paintStars(canvas, (1 - tc) * 0.95);
    if (style == SwitchStyle.weatherDayNight && t < 0.5) {
      // 夜晚流星：随 t 划过，静态帧也成立。
      final p = (1 - t * 2).clamp(0.0, 1.0);
      final head = Offset(14 + 26 * p, 22 - 13 * p);
      canvas.drawLine(
        head,
        head + const Offset(-11, 5),
        Paint()
          ..shader = LinearGradient(
            colors: [Colors.white, Colors.white.withValues(alpha: 0)],
          ).createShader(Rect.fromPoints(head, head + const Offset(-11, 5)))
          ..strokeWidth = 1.8
          ..strokeCap = StrokeCap.round,
      );
    }
    if (sunset) {
      final hill = Paint()
        ..color = _mix(const Color(0xFF232348), const Color(0xFF3D7A52));
      canvas.drawOval(
        Rect.fromCenter(center: const Offset(12, 38), width: 46, height: 26),
        hill,
      );
      canvas.drawOval(
        Rect.fromCenter(center: const Offset(42, 39), width: 52, height: 28),
        Paint()..color = _mix(const Color(0xFF191936), const Color(0xFF2F6544)),
      );
    }
    _paintCloud(
      canvas,
      Offset(15 - 10 * (1 - t), 24),
      minimal ? 0.8 : 1,
      0.95 * t,
    );
    if (!minimal) {
      _paintCloud(canvas, Offset(30 - 8 * (1 - t), 12), 0.65, 0.85 * t);
    }
    canvas.restore();
    _paintSunMoon(canvas, knobX, knobY);
  }

  void _knob(
    Canvas canvas,
    double x,
    List<Color> colors, {
    double stretch = 1,
    List<BoxShadow>? shadows,
  }) {
    final rect = Rect.fromCenter(
      center: Offset(x, 16),
      width: 26 * stretch,
      height: 26,
    );
    for (final shadow
        in shadows ??
            const [
              BoxShadow(
                color: Color(0x33000000),
                blurRadius: 6,
                offset: Offset(0, 2),
              ),
            ]) {
      canvas.drawOval(
        rect.shift(shadow.offset),
        Paint()
          ..color = shadow.color
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, shadow.blurRadius),
      );
    }
    canvas.drawOval(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
        ).createShader(rect),
    );
  }

  void _paintGlass(Canvas canvas, RRect track, double knobX) {
    canvas.drawRRect(
      track,
      Paint()
        ..color = (dark ? Colors.white : const Color(0xFFCDD2E1)).withValues(
          alpha: dark ? 0.16 : 0.45,
        ),
    );
    if (t > 0) {
      canvas.save();
      canvas.clipRRect(track);
      canvas.drawRect(
        track.outerRect,
        Paint()
          ..shader = LinearGradient(
            colors: [
              accent.withValues(alpha: 0.55 * tc),
              accent.withValues(alpha: tc),
            ],
          ).createShader(track.outerRect),
      );
      canvas.restore();
    }
    canvas.drawRRect(
      track.deflate(0.5),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = Colors.white.withValues(alpha: dark ? 0.35 : 0.9),
    );
    _knob(canvas, knobX, const [
      Color(0xF2FFFFFF),
      Color(0xBFEFF3FF),
    ], stretch: pressed ? 1.18 : 1);
    if (t > 0) {
      final check = Paint()
        ..color = accent.withValues(alpha: tc)
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      final path = Path()
        ..moveTo(knobX - 5, 16.5)
        ..lineTo(knobX - 1.5, 20)
        ..lineTo(knobX + 5.5, 12.5);
      canvas.drawPath(path, check);
    }
  }

  void _paintStarry(Canvas canvas, RRect track, double knobX) {
    _trackGradient(canvas, track, [
      _mix(
        const Color(0xFF333A75),
        Color.lerp(accent, const Color(0xFF7A5CFF), 0.4)!,
      ),
      _mix(const Color(0xFF141838), const Color(0xFF1C2148)),
    ]);
    canvas.save();
    canvas.clipRRect(track);
    _paintStars(canvas, 0.95 - 0.6 * tc);
    canvas.restore();
    canvas.drawRRect(
      track.deflate(0.75),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = Color.lerp(
          accent,
          const Color(0xFF2A2F55),
          0.45,
        )!.withValues(alpha: 0.5 + 0.5 * tc),
    );
    _glow(canvas, Offset(knobX, 16), 19, accent.withValues(alpha: 0.55));
    _knob(canvas, knobX, const [
      Color(0xFFFFFFFF),
      Color(0xFFDFE4FF),
      Color(0xFFAAB4E8),
    ]);
  }

  void _paintPress(Canvas canvas, RRect track, double knobX) {
    // 厚度底边。
    canvas.drawRRect(
      track.shift(const Offset(0, 3)),
      Paint()..color = dark ? const Color(0xFF3A3A44) : const Color(0xFFB9B9C6),
    );
    _trackGradient(canvas, track, [
      _mix(
        dark ? const Color(0xFF4A4A55) : const Color(0xFFD8D8E0),
        Color.lerp(accent, Colors.white, 0.25)!,
      ),
      _mix(dark ? const Color(0xFF3A3A44) : const Color(0xFFC6C6D2), accent),
    ]);
    _knob(
      canvas,
      knobX,
      const [Color(0xFFFFFFFF), Color(0xFFE3E6F0)],
      shadows: const [
        BoxShadow(color: Color(0xFFB4B8C8), offset: Offset(0, 2.5)),
        BoxShadow(
          color: Color(0x2E28325A),
          blurRadius: 7,
          offset: Offset(0, 4),
        ),
      ],
    );
  }

  void _paintAurora(Canvas canvas, RRect track, double knobX) {
    canvas.save();
    canvas.clipRRect(track);
    canvas.drawRect(
      track.outerRect,
      Paint()..color = _mix(const Color(0xFF1E2A4A), const Color(0xFF243B6B)),
    );
    final blobs = [
      (accent, const Offset(14, 10)),
      (const Color(0xFF2EE6A8), const Offset(30, 22)),
      (const Color(0xFF8A5CFF), const Offset(44, 9)),
    ];
    for (final (color, center) in blobs) {
      _glow(
        canvas,
        center + Offset(6 * tc - 3, 0),
        19,
        color.withValues(alpha: 0.3 + 0.5 * tc),
      );
    }
    canvas.restore();
    _glow(canvas, Offset(knobX, 16), 19, accent.withValues(alpha: 0.45 * tc));
    _knob(canvas, knobX, const [
      Color(0xFFFFFFFF),
      Color(0xFFE8F4FF),
    ], stretch: pressed ? 1.22 : 1 + 0.08 * math.sin(t * math.pi));
  }

  @override
  bool shouldRepaint(_SwitchPainter old) =>
      old.style != style ||
      old.t != t ||
      old.accent != accent ||
      old.dark != dark ||
      old.pressed != pressed ||
      old.enabled != enabled;
}

extension _ClassicStyles on _SwitchPainter {
  /// 第一批 A–D：主题色轨道 + 白滑块，靠动效区分。
  void _paintClassic(Canvas canvas, RRect track, double knobX) {
    final offTrack = dark ? const Color(0xFF48484F) : const Color(0xFFD8D8E0);
    // D 液体拉伸开态深灰轨道（预览原样），其余开态主题色。
    final onTrack = style == SwitchStyle.liquid
        ? const Color(0xFF3A3A42)
        : accent;
    _trackGradient(canvas, track, [
      _mix(offTrack, Color.lerp(onTrack, Colors.white, 0.18)!),
      _mix(offTrack, onTrack),
    ]);
    if (style == SwitchStyle.shine && t > 0) {
      // B 光泽扫过：斜光带随 t 从左扫到右。
      canvas.save();
      canvas.clipRRect(track);
      final sweepX = -30 + 110 * t;
      canvas.save();
      canvas.translate(sweepX, 0);
      canvas.transform(Matrix4.skewX(-0.32).storage);
      canvas.drawRect(
        const Rect.fromLTWH(0, 0, 26, 32),
        Paint()
          ..shader = LinearGradient(
            colors: [
              Colors.white.withValues(alpha: 0),
              Colors.white.withValues(alpha: 0.55 * tc),
              Colors.white.withValues(alpha: 0),
            ],
          ).createShader(const Rect.fromLTWH(0, 0, 26, 32)),
      );
      canvas.restore();
      canvas.restore();
      canvas.drawRRect(
        track.inflate(2),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..color = accent.withValues(alpha: 0.25 * tc),
      );
    }
    final stretch = switch (style) {
      SwitchStyle.elastic => pressed ? 1.3 : 1 + 0.12 * _bounce(),
      SwitchStyle.liquid => pressed ? 1.45 : 1 + 0.3 * _bounce(),
      _ => 1.0,
    };
    _knob(canvas, knobX, const [
      Color(0xFFFFFFFF),
      Color(0xFFE9EBF2),
    ], stretch: stretch);
    if (style == SwitchStyle.iconMorph) {
      // C 图标变化：关叉号、开对勾，旋转缩放交叉淡化。
      final xPaint = Paint()
        ..color = const Color(0xFF8A8A94).withValues(alpha: 1 - tc)
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round;
      final r = 4.5 * (1 - 0.4 * t);
      canvas.drawLine(
        Offset(knobX - r, 16 - r),
        Offset(knobX + r, 16 + r),
        xPaint,
      );
      canvas.drawLine(
        Offset(knobX + r, 16 - r),
        Offset(knobX - r, 16 + r),
        xPaint,
      );
      if (t > 0) {
        final check = Paint()
          ..color = accent.withValues(alpha: tc)
          ..strokeWidth = 2.4
          ..strokeCap = StrokeCap.round
          ..style = PaintingStyle.stroke;
        canvas.drawPath(
          Path()
            ..moveTo(knobX - 5.5, 16.5)
            ..lineTo(knobX - 1.5, 20.5)
            ..lineTo(knobX + 6, 12),
          check,
        );
      }
    }
  }

  double _bounce() {
    // 滑动中段拉伸、两端收回，模拟弹性/液体形变。
    final v = t.clamp(0.0, 1.0);
    return v * (1 - v) * 4 * 0.25;
  }
}
