import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../models/cmusic_models.dart';
import '../models/reader_mode.dart';
import '../rendering/barline_framing.dart';

/// Interactive single sheet page for Horizontal Page-Flip mode (with Edit/Add support).
class HorizontalSheetPage extends StatefulWidget {
  final int pageIndex;
  final CmusicPage pageData;
  final ui.Image? image;
  final ReaderMode mode;
  final bool autoCenter;
  final CmusicFeature? selectedFeature;
  final VoidCallback onCenterTap;
  final VoidCallback onLeftEdgeTap;
  final VoidCallback onRightEdgeTap;
  final void Function(int pageIndex, Offset imgPos, double hitPadImg, double screenFracX) onEditTap;
  final void Function(int pageIndex, Rect imgRect, double screenFracX) onAddBoxDrawn;

  const HorizontalSheetPage({
    super.key,
    required this.pageIndex,
    required this.pageData,
    required this.image,
    required this.mode,
    required this.autoCenter,
    required this.selectedFeature,
    required this.onCenterTap,
    required this.onLeftEdgeTap,
    required this.onRightEdgeTap,
    required this.onEditTap,
    required this.onAddBoxDrawn,
  });

  @override
  State<HorizontalSheetPage> createState() => HorizontalSheetPageState();
}

class HorizontalSheetPageState extends State<HorizontalSheetPage> {
  final TransformationController _transformController = TransformationController();
  Offset? _doubleTapDownPos;
  Offset? _addStartImg;
  Offset? _addEndImg;

  @override
  void dispose() {
    _transformController.dispose();
    super.dispose();
  }

  Rect _nativeCropRect(ui.Image image) {
    final nativeW = widget.pageData.width > 0 ? widget.pageData.width.toDouble() : image.width.toDouble();
    final nativeH = widget.pageData.height > 0 ? widget.pageData.height.toDouble() : image.height.toDouble();
    if (!widget.autoCenter) return Rect.fromLTWH(0, 0, nativeW, nativeH);
    final bounds = MusicHorizontalBounds.fromPage(
      widget.pageData,
      imageWidth: nativeW,
      imageHeight: nativeH,
    );
    return bounds.isTight
        ? Rect.fromLTRB(bounds.left, 0, bounds.right, nativeH)
        : Rect.fromLTWH(0, 0, nativeW, nativeH);
  }

  (Offset, double)? _viewportToNativeImg(Offset localPos, Size viewport, ui.Image image) {
    final crop = _nativeCropRect(image);
    final scenePt = _transformController.toScene(localPos);
    final fitScale = math.min(viewport.width / crop.width, viewport.height / crop.height);
    final renderedW = crop.width * fitScale;
    final renderedH = crop.height * fitScale;
    final offX = (viewport.width - renderedW) / 2.0;
    final offY = (viewport.height - renderedH) / 2.0;
    final rx = (scenePt.dx - offX) / fitScale;
    final ry = (scenePt.dy - offY) / fitScale;
    if (rx < 0 || ry < 0 || rx > crop.width || ry > crop.height) return null;
    final zoom = _transformController.value.getMaxScaleOnAxis();
    final imgPxPerScreenPx = 1.0 / math.max(1e-4, fitScale * zoom);
    return (Offset(crop.left + rx, crop.top + ry), imgPxPerScreenPx);
  }

  void _handleDoubleTap(Size viewport) {
    if (widget.mode == ReaderMode.add) return;
    final currentScale = _transformController.value.getMaxScaleOnAxis();
    if (currentScale > 1.25) {
      _transformController.value = Matrix4.identity();
      return;
    }
    final tap = _doubleTapDownPos ?? Offset(viewport.width / 2, viewport.height / 2);
    const targetScale = 2.4;
    final tx = (viewport.width / 2 - tap.dx * targetScale)
        .clamp(viewport.width - viewport.width * targetScale, 0.0);
    final ty = (viewport.height / 2 - tap.dy * targetScale)
        .clamp(viewport.height - viewport.height * targetScale, 0.0);
    _transformController.value = Matrix4.identity()
      ..translateByDouble(tx, ty, 0, 1)
      ..scaleByDouble(targetScale, targetScale, 1, 1);
  }

  @override
  Widget build(BuildContext context) {
    final image = widget.image;
    if (image == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    final nativeW = widget.pageData.width > 0 ? widget.pageData.width.toDouble() : image.width.toDouble();
    final nativeH = widget.pageData.height > 0 ? widget.pageData.height.toDouble() : image.height.toDouble();
    final cropNative = _nativeCropRect(image);
    final sx = image.width / nativeW;
    final sy = image.height / nativeH;
    final srcImg = Rect.fromLTRB(
      cropNative.left * sx,
      cropNative.top * sy,
      cropNative.right * sx,
      cropNative.bottom * sy,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.biggest;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onDoubleTapDown: (d) => _doubleTapDownPos = d.localPosition,
          onDoubleTap: () => _handleDoubleTap(viewport),
          onPanStart: widget.mode == ReaderMode.add
              ? (d) {
                  final mapped = _viewportToNativeImg(d.localPosition, viewport, image);
                  if (mapped != null) {
                    setState(() {
                      _addStartImg = mapped.$1;
                      _addEndImg = mapped.$1;
                    });
                  }
                }
              : null,
          onPanUpdate: widget.mode == ReaderMode.add
              ? (d) {
                  final mapped = _viewportToNativeImg(d.localPosition, viewport, image);
                  if (mapped != null && _addStartImg != null) {
                    setState(() => _addEndImg = mapped.$1);
                  }
                }
              : null,
          onPanEnd: widget.mode == ReaderMode.add
              ? (_) {
                  final s = _addStartImg;
                  final e = _addEndImg;
                  setState(() {
                    _addStartImg = null;
                    _addEndImg = null;
                  });
                  if (s != null && e != null) {
                    final r = Rect.fromPoints(s, e);
                    if (r.width >= 4 && r.height >= 4) {
                      final fracX = ((r.center.dx - cropNative.left) / math.max(1.0, cropNative.width))
                          .clamp(0.0, 1.0);
                      widget.onAddBoxDrawn(widget.pageIndex, r, fracX);
                    }
                  }
                }
              : null,
          onTapUp: (details) {
            if (widget.mode != ReaderMode.view) {
              final mapped = _viewportToNativeImg(details.localPosition, viewport, image);
              if (mapped != null) {
                final fracX = (details.localPosition.dx / math.max(1.0, viewport.width)).clamp(0.0, 1.0);
                widget.onEditTap(
                  widget.pageIndex,
                  mapped.$1,
                  math.max(8.0, 18.0 * mapped.$2),
                  fracX,
                );
              }
              return;
            }
            final x = details.localPosition.dx;
            final nearFit = _transformController.value.getMaxScaleOnAxis() <= 1.15;
            if (nearFit && x < viewport.width * 0.14) {
              widget.onLeftEdgeTap();
            } else if (nearFit && x > viewport.width * 0.86) {
              widget.onRightEdgeTap();
            } else {
              widget.onCenterTap();
            }
          },
          child: InteractiveViewer(
            transformationController: _transformController,
            panEnabled: widget.mode != ReaderMode.add,
            minScale: 1.0,
            maxScale: 6.0,
            child: SizedBox(
              width: viewport.width,
              height: viewport.height,
              child: FittedBox(
                fit: BoxFit.contain,
                child: SizedBox(
                  width: cropNative.width,
                  height: cropNative.height,
                  child: CustomPaint(
                    isComplex: true,
                    painter: _HorizontalPageOverlayPainter(
                      image: image,
                      sourceRect: srcImg,
                      cropNative: cropNative,
                      selectedFeature: widget.selectedFeature,
                      addRectNative: (_addStartImg != null && _addEndImg != null)
                          ? Rect.fromPoints(_addStartImg!, _addEndImg!)
                          : null,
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

class _HorizontalPageOverlayPainter extends CustomPainter {
  final ui.Image image;
  final Rect sourceRect;
  final Rect cropNative;
  final CmusicFeature? selectedFeature;
  final Rect? addRectNative;

  _HorizontalPageOverlayPainter({
    required this.image,
    required this.sourceRect,
    required this.cropNative,
    required this.selectedFeature,
    required this.addRectNative,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || sourceRect.isEmpty) return;
    canvas.drawImageRect(image, sourceRect, Offset.zero & size, Paint()..filterQuality = FilterQuality.low);

    if (selectedFeature != null) {
      final f = selectedFeature!;
      final r = f.rect.shift(Offset(-cropNative.left, -cropNative.top));
      final c = f.center.toOffset() - Offset(cropNative.left, cropNative.top);
      canvas.drawRect(r, Paint()..color = const Color(0x2200E5FF));
      canvas.drawRect(
        r.inflate(2.0),
        Paint()
          ..color = const Color(0xFF00E5FF)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.0,
      );
      final crossPaint = Paint()
        ..color = const Color(0xFFFF4081)
        ..strokeWidth = 2.5;
      canvas.drawLine(Offset(c.dx - 12, c.dy), Offset(c.dx + 12, c.dy), crossPaint);
      canvas.drawLine(Offset(c.dx, c.dy - 12), Offset(c.dx, c.dy + 12), crossPaint);
    }

    if (addRectNative != null) {
      final r = addRectNative!.shift(Offset(-cropNative.left, -cropNative.top));
      canvas.drawRect(r, Paint()..color = const Color(0x2800E676));
      canvas.drawRect(
        r,
        Paint()
          ..color = const Color(0xFF00E676)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HorizontalPageOverlayPainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.sourceRect != sourceRect ||
        oldDelegate.selectedFeature != selectedFeature ||
        oldDelegate.addRectNative != addRectNative;
  }
}
