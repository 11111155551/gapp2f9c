import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../app_scope.dart';

/// 播放页/详情页头部图标统一规范：24px、rounded 系列、
/// 视觉重量一致（退出箭头/返回箭头/主页图标同尺寸同粗细）。
const playerHeaderIconSize = 24.0;

/// 向下退出箭头：Material keyboard_arrow_down 线条过细，与
/// 旁边的实心主页图标粗细不一致；自绘同等线宽的圆头 chevron。
class PlayerChevronDownIcon extends StatelessWidget {
  const PlayerChevronDownIcon({super.key, this.color = Colors.white});
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: playerHeaderIconSize,
    child: CustomPaint(painter: _ChevronDownPainter(color)),
  );
}

class _ChevronDownPainter extends CustomPainter {
  _ChevronDownPainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.6
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final w = size.width;
    final h = size.height;
    final path = Path()
      ..moveTo(w * 0.22, h * 0.36)
      ..lineTo(w * 0.5, h * 0.64)
      ..lineTo(w * 0.78, h * 0.36);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_ChevronDownPainter old) => old.color != color;
}

class PlayerHomeButton extends StatelessWidget {
  const PlayerHomeButton({super.key, this.size = 48});
  final double size;

  static bool available(BuildContext context) =>
      defaultTargetPlatform == TargetPlatform.android &&
      AppScope.formFactorOf(context) == FormFactor.phone;

  @override
  Widget build(BuildContext context) => IconButton(
    onPressed: () => Navigator.of(
      context,
      rootNavigator: true,
    ).popUntil((route) => route.isFirst),
    icon: const Icon(Icons.home_rounded, size: playerHeaderIconSize),
    color: Colors.white,
    tooltip: tr('返回主页'),
    style: IconButton.styleFrom(
      fixedSize: Size.square(size),
      padding: EdgeInsets.zero,
    ),
  );
}
