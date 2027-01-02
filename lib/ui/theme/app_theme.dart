import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'motion.dart';

// Adapted from LimbusCalc's lib/app_theme.dart (GPL-3.0).

abstract final class AppRadius {
  static const double card = 16;
  static const double item = 10;
  static const double control = 10;
  static const double tag = 4;
}

extension NavigationColors on ColorScheme {
  Color get navBar =>
      brightness == Brightness.dark ? const Color(0xFF303134) : Colors.white;

  Color accentOn(Color base, {double dark = .20, double light = .10}) =>
      Color.alphaBlend(
        primary.withValues(alpha: brightness == Brightness.dark ? dark : light),
        base,
      );
}

RoundedSuperellipseBorder smoothShape(
  double radius, {
  BorderSide side = BorderSide.none,
}) => RoundedSuperellipseBorder(
  borderRadius: BorderRadius.circular(radius),
  side: side,
);

class SmoothInputBorder extends InputBorder {
  const SmoothInputBorder({
    super.borderSide = const BorderSide(),
    this.radius = AppRadius.control,
  });

  final double radius;

  RoundedSuperellipseBorder get _shape => smoothShape(radius, side: borderSide);

  @override
  bool get isOutline => true;

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.all(borderSide.width);

  @override
  SmoothInputBorder copyWith({BorderSide? borderSide}) => SmoothInputBorder(
    borderSide: borderSide ?? this.borderSide,
    radius: radius,
  );

  @override
  ShapeBorder scale(double t) =>
      SmoothInputBorder(borderSide: borderSide.scale(t), radius: radius * t);

  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) => a is SmoothInputBorder
      ? SmoothInputBorder(
          borderSide: BorderSide.lerp(a.borderSide, borderSide, t),
          radius: a.radius + (radius - a.radius) * t,
        )
      : super.lerpFrom(a, t);

  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) => b is SmoothInputBorder
      ? SmoothInputBorder(
          borderSide: BorderSide.lerp(borderSide, b.borderSide, t),
          radius: radius + (b.radius - radius) * t,
        )
      : super.lerpTo(b, t);

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      _shape.getInnerPath(rect, textDirection: textDirection);

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      _shape.getOuterPath(rect, textDirection: textDirection);

  @override
  void paint(
    Canvas canvas,
    Rect rect, {
    double? gapStart,
    double gapExtent = 0.0,
    double gapPercentage = 0.0,
    TextDirection? textDirection,
  }) {
    // outline 型边框必须给浮动标签留缺口，否则标签压在边框线上错位。
    if (gapStart == null || gapExtent <= 0 || gapPercentage <= 0) {
      _shape.paint(canvas, rect, textDirection: textDirection);
      return;
    }
    final extent = gapExtent * gapPercentage + 8;
    final start = textDirection == TextDirection.rtl
        ? rect.left + gapStart + 4 - extent
        : rect.left + gapStart - 4;
    canvas.save();
    final clip = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(rect.inflate(4))
      ..addRect(
        Rect.fromLTWH(start, rect.top - 4, extent, borderSide.width + 8),
      );
    canvas.clipPath(clip);
    _shape.paint(canvas, rect, textDirection: textDirection);
    canvas.restore();
  }

  @override
  bool operator ==(Object other) =>
      other is SmoothInputBorder &&
      other.borderSide == borderSide &&
      other.radius == radius;

  @override
  int get hashCode => Object.hash(borderSide, radius);
}

abstract final class AppTheme {
  static List<String> get cjkFontFallback {
    if (Platform.isWindows) {
      return const ['Microsoft YaHei'];
    }
    if (Platform.isIOS || Platform.isMacOS) {
      return const ['PingFang SC', 'Hiragino Sans GB'];
    }
    if (Platform.isLinux) {
      return const [
        'Noto Sans CJK SC',
        'Source Han Sans SC',
        'WenQuanYi Micro Hei',
      ];
    }
    return const ['Noto Sans CJK SC', 'Noto Sans SC'];
  }

  static ThemeMode mode(String preference) => switch (preference) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  static SystemUiOverlayStyle systemBars(Brightness brightness) {
    final icons = brightness == Brightness.dark
        ? Brightness.light
        : Brightness.dark;
    return SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: icons,
      statusBarBrightness: brightness,
      systemStatusBarContrastEnforced: false,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarIconBrightness: icons,
      systemNavigationBarContrastEnforced: false,
    );
  }

  static final _schemes = <(Color, Brightness), ColorScheme>{};

  static ColorScheme _seeded(Color seed, Brightness brightness) {
    final key = (seed, brightness);
    if (_schemes[key] case final cached?) return cached;
    if (_schemes.length >= 24) _schemes.remove(_schemes.keys.first);
    return _schemes[key] = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: brightness,
      dynamicSchemeVariant: seed == Colors.white || seed == Colors.black
          ? DynamicSchemeVariant.monochrome
          : DynamicSchemeVariant.fidelity,
    );
  }

  static WidgetStateProperty<Color?> overlay(Color base) =>
      WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.pressed)) {
          return base.withValues(alpha: 0.12);
        }
        if (states.contains(WidgetState.focused)) {
          return base.withValues(alpha: 0.12);
        }
        if (states.contains(WidgetState.hovered)) {
          return base.withValues(alpha: 0.06);
        }
        return null;
      });

  static ThemeData build(
    Color seed,
    Brightness brightness, {
    required bool television,
    bool pureBlack = false,
  }) {
    final dark = brightness == Brightness.dark;
    final white = seed == Colors.white;
    final seeded = _seeded(seed, brightness);
    final ink = dark ? const Color(0xFFE9EAEC) : const Color(0xFF17212F);
    final muted = dark ? const Color(0xFFA5A8AF) : const Color(0xFF526071);
    final border = dark ? const Color(0xFF3D3F44) : const Color(0xFFE2E7EE);
    final card = dark ? const Color(0xFF252628) : Colors.white;
    final page = dark
        ? const Color(0xFF111214)
        : white
        ? Colors.white
        : const Color(0xFFF0F2F5);
    var scheme = seeded.copyWith(
      surface: page,
      surfaceContainerLowest: card,
      surfaceContainerLow: card,
      surfaceContainer: card,
      surfaceContainerHigh: dark
          ? const Color(0xFF2D2E31)
          : const Color(0xFFF7F8FA),
      surfaceContainerHighest: dark
          ? const Color(0xFF303134)
          : const Color(0xFFF1F4F8),
      onSurface: ink,
      onSurfaceVariant: muted,
      outline: dark ? const Color(0xFF52555B) : const Color(0xFFCBD3DE),
      outlineVariant: border,
      secondaryContainer: seeded.accentOn(card),
      onSecondaryContainer: ink,
      surfaceTint: Colors.transparent,
      inverseSurface: ink,
      onInverseSurface: card,
      error: dark ? const Color(0xFFF87171) : const Color(0xFFDC2626),
      onError: dark ? const Color(0xFF2B0E0E) : Colors.white,
    );
    if (pureBlack && dark) {
      scheme = scheme.copyWith(
        surface: Colors.black,
        surfaceDim: Colors.black,
        surfaceContainerLowest: Colors.black,
        surfaceContainerLow: const Color(0xFF0B0B0B),
        surfaceContainer: const Color(0xFF121212),
        surfaceContainerHigh: const Color(0xFF1A1A1A),
        surfaceContainerHighest: const Color(0xFF242424),
      );
    }
    final field = dark ? const Color(0xFF303135) : const Color(0xFFF1F3F6);
    final hover = dark ? const Color(0xFF37383C) : const Color(0xFFE9ECF0);
    final disabled = dark ? const Color(0xFF8A8F98) : const Color(0xFF748294);
    TextStyle text(double size, FontWeight weight, Color color, {double? h}) =>
        TextStyle(
          fontFamilyFallback: cjkFontFallback,
          fontSize: size,
          fontWeight: weight,
          color: color,
          height: h,
          fontFeatures: const [FontFeature.tabularFigures()],
        );

    final textTheme = TextTheme(
      displaySmall: text(48, FontWeight.w700, ink, h: 1.1),
      headlineMedium: text(28, FontWeight.w700, ink, h: 1.2),
      headlineSmall: text(22, FontWeight.w700, ink, h: 1.25),
      titleLarge: text(19, FontWeight.w700, ink, h: 1.25),
      titleMedium: text(16, FontWeight.w600, ink, h: 1.4),
      titleSmall: text(14, FontWeight.w600, ink, h: 1.4),
      bodyLarge: text(15, FontWeight.w400, ink, h: 1.45),
      bodyMedium: text(14, FontWeight.w400, ink, h: 1.5),
      bodySmall: text(12.5, FontWeight.w400, muted, h: 1.45),
      labelLarge: text(14, FontWeight.w600, ink),
      labelMedium: text(13, FontWeight.w500, muted, h: 1.4),
      labelSmall: text(12, FontWeight.w500, muted),
    );

    InputBorder inputBorder(Color color, [double width = 1]) =>
        SmoothInputBorder(
          borderSide: BorderSide(color: color, width: width),
        );

    final controlShape = smoothShape(AppRadius.control);

    final theme = ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      brightness: brightness,
      fontFamilyFallback: cjkFontFallback,
      textTheme: textTheme,
      scaffoldBackgroundColor: scheme.surface,
      canvasColor: scheme.surfaceContainer,
      dividerColor: border,
      hoverColor: dark ? const Color(0xFF2E2F32) : const Color(0xFFF5F7FA),
      focusColor: scheme.primary.withValues(alpha: 0.12),
      // 全 APP 点击水波纹触感：InkWell/按钮/列表统一经典水波纹扩散，
      // 主题色半透明，只动 Ink 绘制层不占布局、不卡滚动（120 帧）。
      splashFactory: InkRipple.splashFactory,
      splashColor: scheme.primary.withValues(alpha: 0.20),
      highlightColor: scheme.primary.withValues(alpha: 0.08),
      pageTransitionsTheme: pageTransitions(television: television),
      searchBarTheme: SearchBarThemeData(
        backgroundColor: WidgetStatePropertyAll(
          scheme.surfaceContainer.withValues(alpha: .55),
        ),
        elevation: const WidgetStatePropertyAll(0),
        shape: WidgetStatePropertyAll(smoothShape(14)),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 16),
        ),
        constraints: const BoxConstraints(minHeight: 48),
        textStyle: WidgetStatePropertyAll(textTheme.bodyLarge),
        hintStyle: WidgetStatePropertyAll(
          textTheme.bodyLarge?.copyWith(color: disabled),
        ),
      ),
      cardTheme: CardThemeData(
        color: scheme.surfaceContainer,
        elevation: 0,
        margin: EdgeInsets.zero,
        surfaceTintColor: Colors.transparent,
        shadowColor: Colors.transparent,
        shape: smoothShape(AppRadius.card),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: scheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedSuperellipseBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        showDragHandle: true,
        dragHandleColor: border,
        dragHandleSize: const Size(36, 4),
      ),
      dividerTheme: DividerThemeData(color: border, thickness: .6, space: .6),
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        foregroundColor: ink,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        centerTitle: false,
        titleTextStyle: textTheme.titleLarge,
        systemOverlayStyle: systemBars(brightness),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surfaceContainer,
        surfaceTintColor: Colors.transparent,
        shape: smoothShape(AppRadius.card),
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        titleTextStyle: textTheme.titleLarge,
        contentTextStyle: textTheme.bodyMedium,
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: scheme.primary,
        selectionColor: scheme.primary.withValues(alpha: 0.24),
        selectionHandleColor: scheme.primary,
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        filled: true,
        fillColor: field,
        hoverColor: hover,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 11,
        ),
        border: inputBorder(Colors.transparent, 1.5),
        enabledBorder: inputBorder(Colors.transparent, 1.5),
        focusedBorder: inputBorder(scheme.primary, 1.5),
        errorBorder: inputBorder(scheme.error, 1.5),
        focusedErrorBorder: inputBorder(scheme.error, 1.5),
        disabledBorder: inputBorder(Colors.transparent, 1.5),
        hintStyle: textTheme.bodyMedium?.copyWith(color: disabled),
        suffixStyle: textTheme.bodyMedium?.copyWith(color: muted),
        errorStyle: textTheme.bodySmall?.copyWith(
          color: scheme.error,
          fontSize: 12,
        ),
        errorMaxLines: 2,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: controlShape,
          minimumSize: const Size(0, 44),
          backgroundColor: scheme.primary,
          foregroundColor: scheme.onPrimary,
          textStyle: textTheme.labelLarge,
          elevation: 0,
        ).copyWith(overlayColor: overlay(scheme.onPrimary)),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: controlShape,
          minimumSize: const Size(0, 44),
          side: BorderSide(color: scheme.outline),
          foregroundColor: ink,
          textStyle: textTheme.labelLarge,
        ).copyWith(overlayColor: overlay(ink)),
      ),
      textButtonTheme: TextButtonThemeData(
        style: ButtonStyle(
          shape: WidgetStatePropertyAll(controlShape),
          minimumSize: const WidgetStatePropertyAll(Size(0, 44)),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 12),
          ),
          textStyle: WidgetStatePropertyAll(
            textTheme.labelLarge?.copyWith(fontSize: 13.5),
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.disabled) ? disabled : scheme.primary,
          ),
          iconColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.disabled) ? disabled : scheme.primary,
          ),
          iconSize: const WidgetStatePropertyAll(16),
          overlayColor: overlay(scheme.primary),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          shape: WidgetStatePropertyAll(controlShape),
          minimumSize: const WidgetStatePropertyAll(Size(40, 40)),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.disabled) ? disabled : ink,
          ),
          overlayColor: overlay(ink),
        ),
      ),
      switchTheme: SwitchThemeData(
        trackOutlineColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected)
              ? scheme.primary
              : scheme.outline,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected)
              ? scheme.primary
              : scheme.surfaceContainerHighest,
        ),
        thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? scheme.onPrimary : muted,
        ),
        overlayColor: overlay(scheme.primary),
      ),
      radioTheme: RadioThemeData(
        fillColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? scheme.primary : muted,
        ),
        overlayColor: overlay(scheme.primary),
      ),
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(scheme.navBar),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          elevation: const WidgetStatePropertyAll(3),
          shadowColor: WidgetStatePropertyAll(
            Colors.black.withValues(alpha: 0.35),
          ),
          shape: WidgetStatePropertyAll(smoothShape(AppRadius.item)),
          padding: const WidgetStatePropertyAll(EdgeInsets.all(6)),
        ),
      ),
      menuButtonTheme: MenuButtonThemeData(
        style: ButtonStyle(
          shape: WidgetStatePropertyAll(controlShape),
          minimumSize: const WidgetStatePropertyAll(Size(0, 44)),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 12),
          ),
          textStyle: WidgetStatePropertyAll(textTheme.bodyMedium),
          foregroundColor: WidgetStatePropertyAll(ink),
          iconColor: WidgetStatePropertyAll(muted),
          overlayColor: overlay(ink),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        waitDuration: const Duration(milliseconds: 300),
        textStyle: textTheme.bodySmall?.copyWith(
          color: scheme.surfaceContainer,
        ),
        decoration: ShapeDecoration(
          color: ink,
          shape: smoothShape(AppRadius.tag),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: scheme.surfaceContainerHighest.withValues(alpha: .55),
        selectedColor: scheme.primary.withValues(alpha: .14),
        disabledColor: scheme.surfaceContainerHighest.withValues(alpha: .3),
        side: BorderSide(color: border.withValues(alpha: .55), width: .6),
        shape: smoothShape(8),
        showCheckmark: false,
        labelStyle: textTheme.labelMedium?.copyWith(color: ink),
        secondaryLabelStyle: textTheme.labelMedium?.copyWith(
          color: scheme.primary,
          fontWeight: FontWeight.w700,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          shape: WidgetStatePropertyAll(smoothShape(AppRadius.control)),
          side: WidgetStatePropertyAll(BorderSide(color: border)),
          backgroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected)
                ? scheme.primary.withValues(alpha: .14)
                : Colors.transparent,
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected) ? scheme.primary : muted,
          ),
          textStyle: WidgetStatePropertyAll(textTheme.labelLarge),
          overlayColor: overlay(scheme.primary),
        ),
      ),
      tabBarTheme: TabBarThemeData(
        dividerColor: Colors.transparent,
        indicator: UnderlineTabIndicator(
          borderSide: BorderSide(color: scheme.primary, width: 3),
          borderRadius: BorderRadius.circular(2),
          insets: const EdgeInsets.symmetric(horizontal: 14),
        ),
        labelColor: ink,
        unselectedLabelColor: muted,
        labelStyle: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
        unselectedLabelStyle: textTheme.titleSmall,
        overlayColor: overlay(ink),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: muted,
        textColor: ink,
        titleTextStyle: textTheme.titleSmall,
        subtitleTextStyle: textTheme.bodySmall,
        shape: smoothShape(AppRadius.item),
        minTileHeight: 52,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        horizontalTitleGap: 12,
        minVerticalPadding: 8,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: scheme.primary,
        linearTrackColor: scheme.primary.withValues(alpha: .14),
        circularTrackColor: scheme.primary.withValues(alpha: .14),
        strokeWidth: 3,
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: scheme.primary,
        inactiveTrackColor: border,
        thumbColor: scheme.primary,
        overlayColor: scheme.primary.withValues(alpha: .12),
        trackHeight: 4,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 9),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        insetPadding: const EdgeInsets.fromLTRB(24, 4, 24, 12),
        backgroundColor: scheme.surfaceContainer,
        contentTextStyle: textTheme.bodyMedium?.copyWith(
          fontWeight: FontWeight.w500,
        ),
        actionTextColor: scheme.primary,
        closeIconColor: scheme.onSurfaceVariant,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: border, width: .6),
        ),
        elevation: 0,
      ),
    );
    return television ? _television(theme) : theme;
  }

  static ThemeData _television(ThemeData theme) {
    final colors = theme.colorScheme;
    final button = ButtonStyle(
      overlayColor: WidgetStateProperty.resolveWith<Color?>(
        (states) => states.contains(WidgetState.focused)
            ? colors.onSurface.withValues(alpha: 0.12)
            : null,
      ),
      minimumSize: const WidgetStatePropertyAll(Size(52, 48)),
    );
    return theme.copyWith(
      // 电视遥控焦点操作不需要水波纹，避免焦点移动时满屏波纹。
      splashFactory: NoSplash.splashFactory,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      focusColor: colors.primary.withValues(alpha: 0.16),
      iconButtonTheme: IconButtonThemeData(style: button),
      filledButtonTheme: FilledButtonThemeData(style: button),
      outlinedButtonTheme: OutlinedButtonThemeData(style: button),
      textButtonTheme: TextButtonThemeData(style: button),
    );
  }
}
