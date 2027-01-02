import 'dart:io';

import 'package:flutter/material.dart';

import '../sections/section_switcher.dart';

/// 页面自带背景层（与根部自定义背景同图同蒙版，无背景时为页面底色）。
/// 过渡时垫在页面下：胶囊间隙透出的是本页背景而不是下层页面的
/// 白块，选项不会合并；顶部玻璃的底也固定，蒙版不反复变。
class PageBackground extends StatelessWidget {
  const PageBackground({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([customBackgroundPath, backgroundMaskClarity]),
    builder: (context, _) {
      final surface = Theme.of(context).colorScheme.surface;
      final path = customBackgroundPath.value;
      return Stack(
        fit: StackFit.expand,
        children: [
          if (path == null)
            ColoredBox(color: surface)
          else ...[
            ColoredBox(color: surface),
            Image.file(
              File(path),
              key: ValueKey(path),
              fit: BoxFit.cover,
              filterQuality: FilterQuality.low,
              gaplessPlayback: true,
              // 按屏幕物理宽解码：原图全尺寸解码进页卡、占内存。
              cacheWidth:
                  (MediaQuery.sizeOf(context).width *
                          MediaQuery.devicePixelRatioOf(context))
                      .clamp(720.0, 1600.0)
                      .round(),
              errorBuilder: (_, _, _) => ColoredBox(color: surface),
            ),
            ColoredBox(
              color: surface.withValues(
                alpha: (1 - backgroundMaskClarity.value).clamp(0.0, 1.0),
              ),
            ),
          ],
          child,
        ],
      );
    },
  );
}
