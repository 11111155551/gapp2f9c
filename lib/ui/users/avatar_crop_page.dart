import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';

/// 头像裁剪页：拖动图片调位置，双指捏合或下方滑杆调大小，
/// 圆形框内即最终头像，确认后把裁剪结果存为正方形 PNG 并返回路径。
class AvatarCropPage extends StatefulWidget {
  const AvatarCropPage({super.key, required this.sourcePath});
  final String sourcePath;

  @override
  State<AvatarCropPage> createState() => _AvatarCropPageState();
}

class _AvatarCropPageState extends State<AvatarCropPage> {
  ui.Image? _image;
  String? _error;
  var _saving = false;

  // _scale 为相对「刚好盖满圆形框」的倍数，>=1 保证框内不留空。
  var _scale = 1.0;
  var _offset = Offset.zero; // 图片左上角相对裁剪框左上角的位置
  var _viewport = 0.0; // 裁剪框边长（正方形，圆形取内切圆）

  var _gestureScale = 1.0;
  var _gestureOffset = Offset.zero;
  var _gestureFocal = Offset.zero;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final bytes = await File(widget.sourcePath).readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      if (!mounted) return;
      setState(() {
        _image = frame.image;
        _reset();
      });
    } catch (_) {
      if (mounted) setState(() => _error = tr('这张图片读不出来，换一张试试'));
    }
  }

  Size get _baseSize {
    final image = _image!;
    final ratio = image.width / image.height;
    return ratio >= 1
        ? Size(_viewport * ratio, _viewport)
        : Size(_viewport, _viewport / ratio);
  }

  Size get _displaySize => _baseSize * _scale;

  Offset _clampOffset(Offset offset, Size display) => Offset(
    offset.dx.clamp(_viewport - display.width, 0.0),
    offset.dy.clamp(_viewport - display.height, 0.0),
  );

  void _reset() {
    _scale = 1.0;
    if (_image == null || _viewport == 0) {
      _offset = Offset.zero;
      return;
    }
    final display = _displaySize;
    _offset = Offset(
      (_viewport - display.width) / 2,
      (_viewport - display.height) / 2,
    );
  }

  void _setScale(double scale, {Offset? focal}) {
    final next = scale.clamp(1.0, 4.0);
    if (next == _scale) return;
    final center = focal ?? Offset(_viewport / 2, _viewport / 2);
    // 以焦点为锚缩放，焦点下的图片内容保持不动。
    final anchored = center - (center - _offset) * (next / _scale);
    _scale = next;
    _offset = _clampOffset(anchored, _displaySize);
  }

  Future<void> _confirm() async {
    final image = _image;
    if (image == null || _saving) return;
    setState(() => _saving = true);
    try {
      final display = _displaySize;
      final cropSide = _viewport / display.width * image.width;
      final src = Rect.fromLTWH(
        -_offset.dx / display.width * image.width,
        -_offset.dy / display.height * image.height,
        cropSide,
        cropSide,
      );
      const out = 512.0;
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawImageRect(
        image,
        src,
        const Rect.fromLTWH(0, 0, out, out),
        Paint()..filterQuality = FilterQuality.high,
      );
      final cropped = await recorder.endRecording().toImage(
        out.toInt(),
        out.toInt(),
      );
      final data = await cropped.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError(tr('头像保存失败，再试一次'));
      final dir = await getApplicationSupportDirectory();
      final avatars = Directory(path.join(dir.path, 'avatars'));
      await avatars.create(recursive: true);
      final dest = path.join(
        avatars.path,
        'avatar_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await File(dest).writeAsBytes(data.buffer.asUint8List(), flush: true);
      if (mounted) Navigator.pop(context, dest);
    } catch (failure) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = failure is StateError ? failure.message : '$failure';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final image = _image;
    return Scaffold(
      appBar: AppBar(
        title: Text(tr('调节头像')),
        actions: [
          TextButton(
            onPressed: image == null || _saving ? null : () => setState(_reset),
            child: Text(tr('重置')),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final side = math.min(
                    constraints.maxWidth - 48,
                    constraints.maxHeight - 32,
                  );
                  if (side > 0 && (side - _viewport).abs() > 0.5) {
                    // 框大小变化（旋转/分屏）时按比例换算已有调节。
                    final old = _viewport;
                    _viewport = side;
                    if (image != null && old > 0) {
                      _offset = _clampOffset(
                        _offset * (side / old),
                        _displaySize,
                      );
                    } else if (image != null) {
                      _reset();
                    }
                  }
                  return Center(
                    child: SizedBox(
                      width: side,
                      height: side,
                      child: image == null
                          ? Center(
                              child: _error == null
                                  ? const CircularProgressIndicator()
                                  : Text(
                                      _error!,
                                      style: TextStyle(color: colors.error),
                                    ),
                            )
                          : GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onScaleStart: (details) {
                                _gestureScale = _scale;
                                _gestureOffset = _offset;
                                _gestureFocal = details.localFocalPoint;
                              },
                              onScaleUpdate: (details) {
                                setState(() {
                                  _scale = (_gestureScale * details.scale)
                                      .clamp(1.0, 4.0);
                                  final zoom = _scale / _gestureScale;
                                  final moved =
                                      _gestureFocal -
                                      (_gestureFocal - _gestureOffset) * zoom +
                                      (details.localFocalPoint - _gestureFocal);
                                  _offset = _clampOffset(moved, _displaySize);
                                });
                              },
                              // 只留圆形：圆外图片不显示，无黑边。
                              child: ClipOval(
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    Positioned(
                                      left: _offset.dx,
                                      top: _offset.dy,
                                      width: _displaySize.width,
                                      height: _displaySize.height,
                                      child: RawImage(
                                        image: image,
                                        fit: BoxFit.fill,
                                        filterQuality: FilterQuality.medium,
                                      ),
                                    ),
                                    Positioned.fill(
                                      child: CustomPaint(
                                        painter: _CircleMaskPainter(
                                          scrim: Colors.transparent,
                                          ring: colors.primary,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                    ),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: Text(
                tr('拖动图片调位置，双指捏合或拉滑杆调大小，圆圈里就是头像'),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
              child: Row(
                children: [
                  const Icon(Icons.zoom_out_rounded, size: 20),
                  Expanded(
                    child: Slider(
                      value: _scale,
                      min: 1,
                      max: 4,
                      onChanged: image == null
                          ? null
                          : (value) => setState(() => _setScale(value)),
                    ),
                  ),
                  const Icon(Icons.zoom_in_rounded, size: 20),
                ],
              ),
            ),
            if (_error != null && image != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                child: Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.error,
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: Row(
                spacing: 12,
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _saving
                          ? null
                          : () => Navigator.maybePop(context),
                      child: Text(tr('取消')),
                    ),
                  ),
                  Expanded(
                    child: FilledButton(
                      onPressed: image == null || _saving ? null : _confirm,
                      child: Text(_saving ? tr('正在保存…') : tr('用这张头像')),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CircleMaskPainter extends CustomPainter {
  const _CircleMaskPainter({required this.scrim, required this.ring});
  final Color scrim;
  final Color ring;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final hole = Path()
      ..addRect(rect)
      ..addOval(rect)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(hole, Paint()..color = scrim);
    canvas.drawCircle(
      size.center(Offset.zero),
      size.shortestSide / 2 - 1,
      Paint()
        ..color = ring
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_CircleMaskPainter old) =>
      old.scrim != scrim || old.ring != ring;
}
