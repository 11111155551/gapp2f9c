import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../dock_preferences.dart';

class DockGlass extends StatefulWidget {
  const DockGlass({
    super.key,
    required this.selection,
    required this.focusOffset,
    required this.lens,
    required this.lift,
    required this.touch,
    this.leftEdge = 4.0,
    this.material = DockMaterial.liquidGlass,
    this.opacity = dockDefaultLiquidGlassOpacity,
    required this.child,
  });

  // 顶部留足阴影淡出空间，避免阴影被硬裁成灰色带（2.0.13 修复保留）。
  static const bleed = 28.0;
  static final frostedBlur = ui.ImageFilter.blur(
    sigmaX: 10,
    sigmaY: 10,
    tileMode: ui.TileMode.clamp,
  );

  final Rect selection;
  final Offset focusOffset;
  final Rect lens;
  final double lift;
  final Offset touch;
  final double leftEdge;
  final DockMaterial material;
  final double opacity;
  final Widget child;

  @override
  State<DockGlass> createState() => _DockGlassState();
}

class _DockGlassState extends State<DockGlass>
    with SingleTickerProviderStateMixin {
  late final _dots = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 4),
  );
  static Future<ui.FragmentProgram>? _programCache;
  // 已加载的 program 全进程复用：底栏 State 重建时同步拿到 shader，
  // 不再先画一帧磨砂兜底、下一帧切液态玻璃（背景闪变来源之一）。
  static ui.FragmentProgram? _loadedProgram;
  static Future<ui.FragmentProgram> _loadProgram() =>
      _programCache ??= ui.FragmentProgram.fromAsset('shaders/dock_glass.frag');
  static final _frost = ui.ImageFilter.blur(sigmaX: 6, sigmaY: 6);
  // 倾斜感应量化+去重：传感器高频事件不再每帧重建整条底栏（卡顿来源），
  // 0.05 步进对 rim 光泽移动无可见差别。
  static final _tilt = const EventChannel('duanju/dock_tilt')
      .receiveBroadcastStream()
      .map(
        (value) => Offset(
          ((value[0] as double) * 20).round() / 20,
          ((value[1] as double) * 20).round() / 20,
        ),
      )
      .distinct();
  _GlassPass? _base;
  _GlassPass? _lens;
  bool _loading = false;
  Offset _pointer = Offset.zero;

  void _hover(PointerEvent event) {
    final size = context.size!;
    final point = event.localPosition;
    final next = Offset(
      2 * point.dx / size.width - 1,
      2 * point.dy / size.height - 1,
    );
    if ((_pointer - next).distanceSquared > .0004) {
      setState(() => _pointer = next);
    }
  }

  @override
  void initState() {
    super.initState();
    final program = _loadedProgram;
    if (program != null && ui.ImageFilter.isShaderFilterSupported) {
      _base = _GlassPass(program);
      _lens = _GlassPass(program);
    }
    _ensureShaderLoaded();
    if (widget.material == DockMaterial.particleDots) _dots.repeat();
  }

  @override
  void didUpdateWidget(DockGlass oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.material != oldWidget.material) {
      if (widget.material == DockMaterial.particleDots) {
        _dots.repeat();
      } else {
        _dots.stop();
      }
      if (widget.material == DockMaterial.liquidGlass ||
          widget.material == DockMaterial.particleDots) {
        _ensureShaderLoaded();
      } else if (_pointer != Offset.zero) {
        _pointer = Offset.zero;
      }
    }
  }

  void _ensureShaderLoaded() {
    if ((widget.material != DockMaterial.liquidGlass &&
            widget.material != DockMaterial.particleDots) ||
        _base != null ||
        _loading ||
        !ui.ImageFilter.isShaderFilterSupported) {
      return;
    }
    _loading = true;
    _load();
  }

  Future<void> _load() async {
    try {
      final program = await _loadProgram();
      _loadedProgram = program;
      if (!mounted) return;
      setState(() {
        _base = _GlassPass(program);
        _lens = _GlassPass(program);
        _loading = false;
      });
    } catch (error) {
      _loading = false;
      debugPrint('Dock refraction unavailable: $error');
    }
  }

  @override
  void dispose() {
    _dots.dispose();
    _base?.dispose();
    _lens?.dispose();
    super.dispose();
  }

  Widget _buildBody(
    BuildContext context, {
    required Offset tilt,
    required bool glass,
    required bool contrast,
    required ColorScheme colors,
    required bool dark,
    required double opacity,
    required double lift,
    required double ratio,
  }) {
    final radius = BorderRadius.circular(999);
    final tint = dark ? const Color(0xff1c1e23) : Colors.white;
    final solidColor = dark
        ? colors.surfaceContainer
        : colors.surfaceContainerLowest;

    Widget refract({required bool lens}) => Builder(
      builder: (owner) => BackdropFilter(
        filterConfig: _Refraction(
          owner: owner,
          pass: lens ? _lens! : _base!,
          ratio: ratio,
          tilt: tilt,
          touch: lens ? widget.touch - widget.lens.topLeft : widget.touch,
          lensRect: widget.lens,
          pitch: widget.selection.width,
          focusOffset: widget.focusOffset,
          lift: lift,
          dark: dark,
          lens: lens,
          opacity: opacity,
          leftEdge: widget.leftEdge,
        ),
        child: const SizedBox.expand(),
      ),
    );

    final background = switch (widget.material) {
      DockMaterial.solid => ColoredBox(
        color: contrast
            ? colors.surface
            : solidColor.withValues(alpha: opacity),
      ),
      // 背景材质与不透明度只由设置决定：不随 TickerMode（进详情/
      // 切页/后台时路由停用 ticker）切换。以前 ticker 停用时这里退成
      // 不透明 surface、液态玻璃退成磨砂，正是背景透明<->实体闪变。
      // 磨砂/液态玻璃都在背景采样层下垫一层按设置不透明度
      // 的底色：底栏上滑隐藏（平移出裁剪区）再下滑回来时，
      // backdrop 采样层偶尔不恢复、整层消失，垫底保证背景
      // 永远不完全透明；采样正常时它被上层盖住，不改变观感。
      DockMaterial.frosted => Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            color: contrast ? colors.surface : tint.withValues(alpha: opacity),
          ),
          BackdropFilter(
            enabled: !contrast && opacity < .995,
            filter: DockGlass.frostedBlur,
            child: const SizedBox.expand(),
          ),
        ],
      ),
      DockMaterial.liquidGlass => Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            color: contrast
                ? colors.surface
                : tint.withValues(alpha: opacity * (dark ? .5 : .22)),
          ),
          if (glass)
            refract(lens: false)
          else
            BackdropFilter(
              enabled: !contrast && opacity < .995,
              filter: _frost,
              child: const SizedBox.expand(),
            ),
        ],
      ),
      // G1 清透玻璃：轻模糊、高透、亮边，背景几乎原样透过来。
      // 点阵粒子：深色玻璃底，选中处小粒子涟漪（见下方 overlay）。
      DockMaterial.particleDots => Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            color: contrast
                ? colors.surface
                : tint.withValues(alpha: opacity * (dark ? .5 : .22)),
          ),
          if (glass)
            refract(lens: false)
          else
            BackdropFilter(
              enabled: !contrast && opacity < .995,
              filter: _frost,
              child: const SizedBox.expand(),
            ),
        ],
      ),
      DockMaterial.clearGlass => Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            color: contrast
                ? colors.surface
                : tint.withValues(alpha: opacity * .35),
          ),
          BackdropFilter(
            enabled: !contrast,
            filter: _frost,
            child: const SizedBox.expand(),
          ),
        ],
      ),
    };

    final borderColor = switch ((dark, widget.material)) {
      (true, _) => Colors.white.withValues(alpha: .10),
      (false, DockMaterial.frosted) => Colors.white.withValues(alpha: .55),
      (false, _) => colors.outlineVariant.withValues(alpha: .45),
    };

    final innerContent = Stack(
      fit: StackFit.expand,
      children: [
        background,
        Positioned.fromRect(
          rect: widget.selection,
          child: switch (widget.material) {
            DockMaterial.particleDots when !contrast => const SizedBox.expand(),
            DockMaterial.clearGlass when !contrast => DecoratedBox(
              decoration: ShapeDecoration(
                color: Colors.white.withValues(alpha: dark ? .22 : .45),
                shape: StadiumBorder(
                  side: BorderSide(
                    color: Colors.white.withValues(alpha: .8),
                    width: .8,
                  ),
                ),
                shadows: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: .12),
                    blurRadius: 10,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
            ),
            _ => DecoratedBox(
              decoration: ShapeDecoration(
                color: colors.onSurface.withValues(
                  alpha: contrast ? .15 : (dark ? .16 : .12) * (1 - lift),
                ),
                shape: StadiumBorder(
                  side: contrast
                      ? BorderSide(color: colors.onSurface, width: 2)
                      : BorderSide.none,
                ),
              ),
            ),
          },
        ),
        if (widget.material == DockMaterial.particleDots && !contrast)
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: _dots,
                builder: (context, _) => CustomPaint(
                  painter: _ParticleDotsPainter(
                    center: widget.selection.center,
                    pitch: widget.selection.width,
                    phase: _dots.value * math.pi * 2,
                    color: colors.primary,
                    dark: dark,
                  ),
                ),
              ),
            ),
          ),
        RepaintBoundary(child: widget.child),
        if (!glass)
          IgnorePointer(
            child: DecoratedBox(
              decoration: ShapeDecoration(
                shape: StadiumBorder(
                  side: BorderSide(
                    color: borderColor,
                    width: .5,
                  ),
                ),
              ),
            ),
          ),
      ],
    );

    final shell = DecoratedBox(
      decoration: ShapeDecoration(
        shape: const StadiumBorder(),
        shadows: [
          BoxShadow(
            color: Colors.black.withValues(alpha: dark ? .32 : .14),
            blurRadius: 12,
            blurStyle: BlurStyle.outer,
          ),
        ],
      ),
      child: ClipRRect(borderRadius: radius, child: innerContent),
    );

    return Stack(
      clipBehavior: Clip.none,
      fit: StackFit.expand,
      children: [
        shell,
        if (lift > .001 &&
            !contrast &&
            widget.material == DockMaterial.liquidGlass)
          Positioned.fromRect(
            rect: widget.lens,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  shape: const StadiumBorder(),
                  shadows: [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: (dark ? .42 : .23) * lift,
                      ),
                      blurStyle: BlurStyle.outer,
                      blurRadius: 3 + 8 * lift,
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: radius,
                  child: glass
                      ? refract(lens: true)
                      : DecoratedBox(
                          decoration: ShapeDecoration(
                            color: colors.primary.withValues(alpha: .09 * lift),
                            shape: StadiumBorder(
                              side: BorderSide(
                                color: Colors.white.withValues(
                                  alpha: .65 * lift,
                                ),
                              ),
                            ),
                          ),
                        ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final contrast = MediaQuery.highContrastOf(context);
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    // 只看材质设置+高对比+shader 是否就绪；TickerMode/减少动画
    // 不再参与判定，调完什么样就一直什么样，不闪。
    final glass =
        (widget.material == DockMaterial.liquidGlass ||
            widget.material == DockMaterial.particleDots) &&
        !contrast &&
        _base != null;
    final opacity = widget.opacity.clamp(dockOpacityMin, dockOpacityMax);
    final lift =
        widget.material == DockMaterial.solid ||
            widget.material == DockMaterial.frosted
        ? 0.0
        : widget.lift.clamp(0.0, 1.0);
    final ratio = MediaQuery.devicePixelRatioOf(context);

    // 导航背景固定只按设置：转场中也不停用液态玻璃/磨砂
    // 背景采样，否则转场时只剩 tint 垫底变透明、结束恢复
    // 又跳回来（2.0.24 回归，恢复 2.0.18 修好的样子）。
    return _buildDock(
      context,
      glass: glass,
      contrast: contrast,
      colors: colors,
      dark: dark,
      opacity: opacity,
      lift: lift,
      ratio: ratio,
    );
  }

  Widget _buildDock(
    BuildContext context, {
    required bool glass,
    required bool contrast,
    required ColorScheme colors,
    required bool dark,
    required double opacity,
    required double lift,
    required double ratio,
  }) {
    if (!glass) {
      return _buildBody(
        context,
        tilt: Offset.zero,
        glass: false,
        contrast: contrast,
        colors: colors,
        dark: dark,
        opacity: opacity,
        lift: lift,
        ratio: ratio,
      );
    }

    return MouseRegion(
      onHover: _hover,
      onExit: (_) {
        if (_pointer != Offset.zero) setState(() => _pointer = Offset.zero);
      },
      child: StreamBuilder<Offset>(
        stream: Platform.isAndroid ? _tilt : null,
        builder: (context, snapshot) => _buildBody(
          context,
          tilt: snapshot.data ?? _pointer,
          glass: true,
          contrast: contrast,
          colors: colors,
          dark: dark,
          opacity: opacity,
          lift: lift,
          ratio: ratio,
        ),
      ),
    );
  }
}

class _GlassPass {
  _GlassPass(ui.FragmentProgram program)
    : _shaders = [program.fragmentShader(), program.fragmentShader()];

  final List<ui.FragmentShader> _shaders;
  int _index = 0;

  ui.FragmentShader next() => _shaders[_index ^= 1];

  void dispose() {
    for (final shader in _shaders) {
      shader.dispose();
    }
  }
}

class _Refraction implements ImageFilterConfig {
  const _Refraction({
    required this.owner,
    required this.pass,
    required this.ratio,
    required this.tilt,
    required this.touch,
    required this.lensRect,
    required this.pitch,
    required this.focusOffset,
    required this.lift,
    required this.dark,
    required this.lens,
    required this.opacity,
    required this.leftEdge,
  });

  final BuildContext owner;
  final _GlassPass pass;
  final double ratio;
  final Offset tilt;
  final Rect lensRect;
  final double pitch;
  final Offset focusOffset;
  final Offset touch;
  final double lift;
  final bool dark;
  final bool lens;
  final double opacity;
  final double leftEdge;

  @override
  ui.ImageFilter? get filter => null;

  @override
  String get debugShortDescription => lens ? 'dockLens' : 'dockGlass';

  @override
  ui.ImageFilter resolve(ImageFilterContext context) {
    final box = owner.findRenderObject()! as RenderBox;
    final origin = box.localToGlobal(Offset.zero);
    final size = context.bounds.size;
    final shader = pass.next()
      ..setFloat(2, size.width)
      ..setFloat(3, size.height)
      ..setFloat(4, origin.dx)
      ..setFloat(5, origin.dy)
      ..setFloat(6, tilt.dx)
      ..setFloat(7, tilt.dy)
      ..setFloat(8, touch.dx)
      ..setFloat(9, touch.dy)
      ..setFloat(10, ratio)
      ..setFloat(11, lift)
      ..setFloat(12, dark ? 1 : 0)
      ..setFloat(13, lens ? 1 : 0)
      ..setFloat(14, lensRect.center.dx)
      ..setFloat(15, lensRect.center.dy)
      ..setFloat(16, lensRect.width / 2)
      ..setFloat(17, lensRect.height / 2)
      ..setFloat(18, focusOffset.dx)
      ..setFloat(19, focusOffset.dy)
      ..setFloat(20, pitch)
      ..setFloat(21, opacity)
      ..setFloat(22, leftEdge);
    // 不再 compose 一层 sigma 1.1 backdrop 模糊：滚动时每帧多一次
    // 全底栏 backdrop 采样是卡顿来源之一；shader 内 substrate 已有
    // 4 点柔化采样，视觉差别可忽略。
    return ui.ImageFilter.shader(shader);
  }
}

// 视频同款点阵粒子：细密小点、两圈持续涟漪、中心无圆圈感，
// 底边主题色柔光圆形扩散到顶部、往上越浅，颜色随 App 主题。
class _ParticleDotsPainter extends CustomPainter {
  const _ParticleDotsPainter({
    required this.center,
    required this.pitch,
    required this.phase,
    required this.color,
    required this.dark,
  });
  final Offset center;
  final double pitch;
  final double phase;
  final Color color;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final light = Color.lerp(color, Colors.white, dark ? .45 : .15)!;
    // 底边柔光：圆形扩散、模糊化开，不成三角形，范围收在选中段。
    canvas.save();
    canvas.translate(center.dx, size.height + 4);
    canvas.scale(1.05, 1);
    final glowRect = Rect.fromCircle(
      center: Offset.zero,
      radius: pitch * 1.35,
    );
    canvas.drawCircle(
      Offset.zero,
      pitch * 1.35,
      Paint()
        ..shader = RadialGradient(
          colors: [
            light.withValues(alpha: .70),
            color.withValues(alpha: .48),
            color.withValues(alpha: .24),
            color.withValues(alpha: 0),
          ],
          stops: const [0, .35, .65, 1],
        ).createShader(glowRect)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12),
    );
    canvas.restore();

    final radius = pitch * 0.66;
    const step = 4.5;
    final paint = Paint();
    final t = phase * 2.165; // 与预览 t*3.4 同速（控制器 4 秒一圈）
    // 只遍历选中圈范围，不全栏扫描，保 120Hz 流畅。
    final x0 = math.max(step / 2, center.dx - radius);
    final x1 = math.min(size.width, center.dx + radius);
    final y0 = math.max(step / 2, center.dy - 2 - radius);
    final y1 = math.min(size.height, center.dy - 2 + radius);
    for (var x = x0; x < x1; x += step) {
      for (var y = y0; y < y1; y += step) {
        final dx = x - center.dx;
        final dy = y - (center.dy - 2);
        final d = math.sqrt(dx * dx + dy * dy) / radius;
        if (d >= 1) continue;
        final fall = math.pow(1 - d * d, .85).toDouble();
        final amp = math.min(1.0, d * 2.6); // 中心压平，无圆圈边
        final ripple =
            .62 +
            .38 *
                amp *
                math
                    .pow(.5 + .5 * math.sin(d * 12.6 - t), 2.4)
                    .toDouble(); // 两圈持续涟漪
        final shade = .72 + .28 * (y / size.height); // 往上越浅
        final a = ripple * fall * shade * 1.05;
        if (a < .04) continue;
        // 点固定白色不随主题；只有底边柔光随主题色。
        // 浅色底上给白点一层淡淡的蓝灰影，不然看不见。
        if (!dark) {
          paint.color = const Color(
            0xff5b7aa8,
          ).withValues(alpha: a.clamp(0.0, 1.0) * .55);
          canvas.drawCircle(Offset(x, y + .6), .55 + a * .75, paint);
        }
        paint.color = Colors.white.withValues(alpha: a.clamp(0.0, 1.0));
        canvas.drawCircle(Offset(x, y), .55 + a * .75, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_ParticleDotsPainter old) =>
      old.center != center ||
      old.pitch != pitch ||
      old.phase != phase ||
      old.color != color ||
      old.dark != dark;
}
