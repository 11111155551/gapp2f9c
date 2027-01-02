import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../theme/motion.dart';
import '../theme/app_theme.dart';
import 'cover_image.dart';
import 'focus_ring.dart';
import 'label_fit.dart';
import 'motion/motion_widgets.dart';
import 'translated_text.dart';

const _coverRadius = AppRadius.item;

class _PosterButton extends StatefulWidget {
  const _PosterButton({
    required this.cover,
    required this.caption,
    required this.label,
    required this.onTap,
    this.onMore,
    this.focusNode,
    this.autofocus = false,
    this.checked,
    this.landscape = false,
  });
  final Widget cover;
  final List<Widget> caption;
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onMore;
  final FocusNode? focusNode;
  final bool autofocus;
  final bool? checked;
  final bool landscape;

  @override
  State<_PosterButton> createState() => _PosterButtonState();
}

class _PosterButtonState extends State<_PosterButton> {
  bool _focused = false;
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    final visible = focusVisible(_focused);
    final layer = _hovered ? 0.06 : 0.0;
    Widget poster = widget.cover;
    if (layer > 0) {
      poster = Stack(
        fit: StackFit.expand,
        children: [
          poster,
          IgnorePointer(
            child: DecoratedBox(
              decoration: ShapeDecoration(
                shape: smoothShape(_coverRadius),
                color: Theme.of(
                  context,
                ).colorScheme.onSurface.withValues(alpha: layer),
              ),
            ),
          ),
        ],
      );
    }
    if (television || visible) {
      poster = FocusOutline(
        visible: visible,
        radius: _coverRadius,
        child: poster,
      );
    }
    // 水波纹触感：封面图不透明，普通 InkWell 波纹画在图下面看不见，
    // 所以在卡片上层叠一层透明 Material 的 InkWell 让波纹从落点扩散，
    // 同时按下轻缩放 0.97（只动 Transform，不卡封面滚动 120 帧）。
    final button = Stack(
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AspectRatio(
              aspectRatio: widget.landscape ? 16 / 10 : 2 / 3,
              child: poster,
            ),
            ...widget.caption,
          ],
        ),
        Positioned.fill(
          child: Material(
            color: Colors.transparent,
            shape: smoothShape(_coverRadius),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              focusNode: widget.focusNode,
              autofocus: widget.autofocus,
              onTap: widget.onTap,
              onLongPress: widget.onMore,
              onSecondaryTap: widget.onMore,
              onTapDown: television
                  ? null
                  : (_) {
                      if (!_pressed) setState(() => _pressed = true);
                    },
              onTapUp: television
                  ? null
                  : (_) {
                      if (_pressed) setState(() => _pressed = false);
                    },
              onTapCancel: television
                  ? null
                  : () {
                      if (_pressed) setState(() => _pressed = false);
                    },
              onFocusChange: (focused) {
                if (_focused != focused) setState(() => _focused = focused);
              },
              onHover: (hovered) {
                if (_hovered != hovered) setState(() => _hovered = hovered);
              },
              splashFactory: television
                  ? NoSplash.splashFactory
                  : InkRipple.splashFactory,
              splashColor: Theme.of(
                context,
              ).colorScheme.primary.withValues(alpha: 0.22),
              highlightColor: Theme.of(
                context,
              ).colorScheme.primary.withValues(alpha: 0.08),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ],
    );
    Widget content = AnimatedScale(
      scale: _pressed ? 0.97 : (_hovered ? 1.018 : 1),
      duration: Motion.of(context, Motion.short),
      curve: Curves.easeOutCubic,
      child: button,
    );
    if (television) {
      content = AnimatedScale(
        scale: visible ? 1.06 : 1,
        duration: const Duration(milliseconds: 120),
        child: content,
      );
    }
    if (widget.onMore != null && (television || desktopPlatform)) {
      content = CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.contextMenu): widget.onMore!,
        },
        child: content,
      );
    }
    return Semantics(
      label: widget.label,
      checked: widget.checked,
      child: content,
    );
  }
}

Widget _line(BuildContext context, String text, TextStyle style, int lines) =>
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: SizedBox(
        height:
            MediaQuery.textScalerOf(context).scale(style.fontSize!) *
            style.height! *
            lines,
        child: Text(
          text,
          maxLines: lines,
          overflow: TextOverflow.ellipsis,
          style: style,
        ),
      ),
    );

class DramaTile extends StatelessWidget {
  const DramaTile({
    super.key,
    required this.drama,
    required this.onTap,
    this.subtitle,
    this.rank,
    this.onMore,
    this.focusNode,
    this.autofocus = false,
    this.showScore = false,
    this.exploreBlur = false,
    this.watched = false,
    this.landscape = false,
  });
  final Drama drama;
  final VoidCallback onTap;
  final bool showScore;
  final bool exploreBlur;
  final bool watched;
  final String? subtitle;
  final int? rank;
  final VoidCallback? onMore;
  final FocusNode? focusNode;
  final bool autofocus;
  final bool landscape;

  static TextStyle titleStyle(BuildContext context, {bool watched = false}) =>
      TextStyle(
        fontSize: AppScope.of(context).television ? 15 : 14,
        fontWeight: watched ? FontWeight.w400 : FontWeight.w600,
        height: 1.3,
        color: watched ? Theme.of(context).colorScheme.onSurfaceVariant : null,
      );

  static TextStyle subtitleStyle(BuildContext context) => TextStyle(
    fontSize: AppScope.of(context).television ? 13 : 12,
    height: 1.3,
    color: Theme.of(context).colorScheme.onSurfaceVariant,
  );

  static double extentFor(
    BuildContext context,
    double width, {
    bool landscape = false,
  }) => extentForMetrics(
    width,
    textScaler: MediaQuery.textScalerOf(context),
    television: AppScope.of(context).television,
    landscape: landscape,
  );

  static double extentForMetrics(
    double width, {
    required TextScaler textScaler,
    required bool television,
    bool landscape = false,
  }) {
    final title = textScaler.scale(television ? 15 : 14) * 1.3 * 2;
    final subtitle = textScaler.scale(television ? 13 : 12) * 1.3;
    final cover = landscape ? width * 10 / 16 : width * 1.5;
    return (cover + 9 + title + 4 + subtitle).ceilToDouble();
  }

  @override
  Widget build(BuildContext context) => _PosterButton(
    landscape: landscape,
    cover: DramaCover(
      drama: drama,
      radius: _coverRadius,
      rank: rank,
      showScore: showScore,
      exploreBlur: exploreBlur,
      // 网格卡面约 113dp 宽（横版两列约 175dp），按卡面
      // 解码而非详情大图的 380：解码/内存/滚动 raster 都省
      // 约三成，卡面清晰度不变（113*2.75≈311<320）。
      decodeWidth: landscape ? 520 : 320,
    ),
    label: [
      if (rank != null) tr('第{0}名', [rank]),
      drama.title,
      if (watched) tr('已看过'),
      tr('{0}集', [drama.episodes]),
      if (drama.vip) 'VIP',
      if (showScore && drama.score.isNotEmpty) tr('评分{0}', [drama.score]),
    ].join(tr('，')),
    onTap: onTap,
    onMore: onMore,
    focusNode: focusNode,
    autofocus: autofocus,
    caption: [
      const SizedBox(height: 9),
      if (subtitle case final subtitle?) ...[
        _line(context, drama.title, titleStyle(context, watched: watched), 2),
        const SizedBox(height: 4),
        _line(context, subtitle, subtitleStyle(context), 1),
      ] else
        TranslatedText(
          drama.title,
          builder: (translation) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _line(
                context,
                drama.title,
                titleStyle(context, watched: watched),
                1,
              ),
              const SizedBox(height: 4),
              _line(context, translation, subtitleStyle(context), 2),
            ],
          ),
          placeholder: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _line(
                context,
                drama.title,
                titleStyle(context, watched: watched),
                2,
              ),
              const SizedBox(height: 4),
              _line(context, drama.category, subtitleStyle(context), 1),
            ],
          ),
        ),
    ],
  );
}

class ProgressPoster extends StatelessWidget {
  const ProgressPoster({
    super.key,
    required this.drama,
    required this.progress,
    required this.caption,
    this.longCaption,
    required this.onTap,
    this.tag,
    this.onMore,
    this.focusNode,
    this.width,
    this.selected,
    this.badge,
    this.cornerBadge,
    this.landscape = false,
  });
  final Drama drama;
  final double? progress;
  final String caption;
  final String? longCaption;
  final String? tag;
  final String? badge;
  final (String, String)? cornerBadge;
  final bool landscape;
  final VoidCallback onTap;
  final VoidCallback? onMore;
  final FocusNode? focusNode;
  final double? width;
  final bool? selected;

  static double extentFor(
    BuildContext context,
    double width, {
    bool landscape = false,
  }) => extentForMetrics(
    width,
    textScaler: MediaQuery.textScalerOf(context),
    television: AppScope.of(context).television,
    landscape: landscape,
  );

  static double extentForMetrics(
    double width, {
    required TextScaler textScaler,
    required bool television,
    bool landscape = false,
  }) {
    final title = textScaler.scale(television ? 15 : 14) * 1.3;
    final caption = textScaler.scale(television ? 13 : 12) * 1.3;
    final cover = landscape ? width * 10 / 16 : width * 1.5;
    return (cover + 8 + title + 2 + caption).ceilToDouble();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final television = AppScope.of(context).television;
    final captionStyle = TextStyle(
      fontSize: television ? 13 : 12,
      height: 1.3,
      color: colors.onSurfaceVariant,
    );
    final button = _PosterButton(
      landscape: landscape,
      cover: Stack(
        fit: StackFit.expand,
        children: [
          DramaCover(
            drama: drama,
            radius: _coverRadius,
            details: false,
            decodeWidth: landscape ? 520 : 320,
          ),
          if (tag != null || (badge != null && selected == null))
            Positioned(
              left: 8,
              right: 8,
              top: 8,
              // 模块名与更新状态都要完整显示：两者同时存在时上下两行
              // （模块名靠左、更新靠右），不再同行挤压、不用省略号；
              // 单个角标超长时整体缩小适配卡片宽度，文字不截断。
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (tag case final tag?)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            tag,
                            maxLines: 1,
                            softWrap: false,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (tag != null && badge != null && selected == null)
                    const SizedBox(height: 4),
                  if (badge case final badge? when selected == null)
                    Align(
                      alignment: Alignment.centerRight,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: colors.primary,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            badge,
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                              color: colors.onPrimary,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          if (television)
            const IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.all(Radius.circular(_coverRadius)),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: [.55, 1],
                    colors: [Colors.transparent, Color(0xB3000000)],
                  ),
                ),
              ),
            ),
          if (cornerBadge case (final line1, final line2))
            Positioned(
              left: television ? 8 : 6,
              right: television ? 8 : 6,
              bottom: progress != null ? (television ? 16 : 8) : 6,
              child: Align(
                alignment: Alignment.bottomRight,
                child: IgnorePointer(
                  child: Container(
                    key: const ValueKey('poster-corner-badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.68),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          line1,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: television ? 11.5 : 10.5,
                            fontWeight: FontWeight.w600,
                            height: 1.25,
                          ),
                        ),
                        Text(
                          line2,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.85),
                            fontSize: television ? 10.5 : 9.5,
                            fontWeight: FontWeight.w500,
                            height: 1.25,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (progress case final progress?)
            Positioned(
              left: television ? 8 : _coverRadius,
              right: television ? 8 : _coverRadius,
              bottom: television ? 8 : 0,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(television ? 2 : 1.5),
                child: LinearProgressIndicator(
                  value: progress.clamp(0.0, 1.0),
                  minHeight: television ? 4 : 3,
                  color: colors.primaryFixedDim,
                  backgroundColor: Colors.white.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.zero,
                  stopIndicatorColor: Colors.transparent,
                ),
              ),
            ),
          if (selected case final selected?) ...[
            IgnorePointer(
              child: AnimatedOpacity(
                opacity: selected ? 1 : 0,
                duration: Motion.of(context, Motion.short),
                curve: Motion.standard,
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    shape: smoothShape(_coverRadius, side: BorderSide.none),
                  ),
                ),
              ),
            ),
            Positioned(
              right: 8,
              top: 8,
              child: AnimatedContainer(
                duration: Motion.of(context, Motion.short),
                curve: Motion.standard,
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: selected
                      ? colors.primary
                      : Colors.black.withValues(alpha: 0.35),
                  border: selected
                      ? null
                      : Border.all(color: Colors.white, width: 2),
                ),
                child: ToggleIconSwitcher(
                  child: selected
                      ? Icon(
                          Icons.check_rounded,
                          key: const ValueKey(true),
                          size: 18,
                          color: colors.onPrimary,
                        )
                      : const SizedBox.shrink(key: ValueKey(false)),
                ),
              ),
            ),
          ],
        ],
      ),
      label: [
        drama.title,
        ?tag,
        ?badge,
        if (cornerBadge case (final line1, final line2)) ...[line1, line2],
        longCaption ?? caption,
      ].join(tr('，')),
      checked: selected,
      onTap: onTap,
      onMore: onMore,
      focusNode: focusNode,
      caption: [
        const SizedBox(height: 8),
        _line(
          context,
          drama.title,
          TextStyle(
            fontSize: television ? 15 : 14,
            fontWeight: FontWeight.w600,
            height: 1.3,
          ),
          1,
        ),
        const SizedBox(height: 2),
        if (longCaption case final long?)
          _AdaptiveLine(short: caption, long: long, style: captionStyle)
        else
          _line(context, caption, captionStyle, 1),
      ],
    );
    return switch (width) {
      final width? => SizedBox(width: width, child: button),
      null => button,
    };
  }
}

class _AdaptiveLine extends StatelessWidget {
  const _AdaptiveLine({
    required this.short,
    required this.long,
    required this.style,
  });
  final String short;
  final String long;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final shortChild = _line(context, short, style, 1);
    final longChild = _line(context, long, style, 1);
    return LayoutBuilder(
      builder: (context, constraints) =>
          labelFits(context, long, constraints.maxWidth)
          ? longChild
          : shortChild,
    );
  }
}
