import 'dart:ui';

import 'package:flutter/material.dart';

import '../../models.dart';
import '../app_scope.dart';
import 'cover_image.dart';
import 'motion/motion_widgets.dart';

class CoverBackdrop extends StatelessWidget {
  const CoverBackdrop({
    super.key,
    required this.drama,
    required this.overlay,
    this.sigma = 32,
    this.opacity = 0.85,
    this.transparentPlaceholder = false,
  });
  static const _blurSize = Size(160, 90);
  static const _blurScale = 5.0;
  final Drama drama;
  final Gradient overlay;
  final double sigma;
  final double opacity;
  // 详情页用：封面未解码占位完全透明，不填蓝/白任何颜色，
  // 透出下层自定义背景，封面淡入后正常，不闪色。
  final bool transparentPlaceholder;

  @override
  Widget build(BuildContext context) {
    // 占位不填颜色：填主题色进详情蓝闪、填页面底色白闪。
    // 详情页 transparentPlaceholder 时占位完全透明，透出下层
    // 自定义背景，封面淡入平滑过渡，第一帧不闪任何颜色。
    final fallback = ColoredBox(
      color: transparentPlaceholder
          ? Colors.transparent
          : Theme.of(context).colorScheme.surface,
    );
    final scaledSigma = sigma / _blurScale;
    return Stack(
      fit: StackFit.expand,
      children: [
        ClipRect(
          child: FittedBox(
            fit: BoxFit.cover,
            child: SizedBox.fromSize(
              size: _blurSize,
              child: RepaintBoundary(
                child: Opacity(
                  opacity: opacity,
                  child: ImageFiltered(
                    imageFilter: ImageFilter.blur(
                      sigmaX: scaledSigma,
                      sigmaY: scaledSigma,
                      tileMode: TileMode.clamp,
                    ),
                    child: FadeSwitcher(
                      child: SizedBox.expand(
                        key: ValueKey(drama.id),
                        child: DramaCover.imagesDisabled || drama.id.isEmpty
                            ? fallback
                            : CoverImage(
                                key: ValueKey(
                                  '${drama.id}\u0000${drama.cover}',
                                ),
                                drama: drama,
                                repository: AppScope.of(context).repository,
                                placeholder: fallback,
                                retryable: false,
                                decodeWidth: 96,
                              ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        IgnorePointer(
          child: DecoratedBox(decoration: BoxDecoration(gradient: overlay)),
        ),
      ],
    );
  }
}
