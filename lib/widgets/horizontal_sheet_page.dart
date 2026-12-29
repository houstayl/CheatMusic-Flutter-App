import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../models/cmusic_models.dart';
import '../models/fingering_annotation.dart';
import '../models/reader_mode.dart';
import '../rendering/barline_framing.dart';
import '../rendering/fingering_painter.dart';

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
  final List<FingeringAnnotation> fingerings;
  final bool showFingerings;
  final bool isFingeringMode;
  final bool isFingeringEraserMode;
  final double fingeringSizeScale;
  final void Function(int pageIndex, double normX, double normY, double pagePxW, double pagePxH)?
      onFingeringTap;
  final void Function(
    int pageIndex,
    double normX,
    double normY,
    double pagePxW,
    double pagePxH,
    Offset globalPos,
  )? onFingeringLongPressStart;
  final ValueChanged<Offset>? onFingeringLongPressMove;
  final ValueChanged<Offset>? onFingeringLongPressEnd;
  final ValueChanged<String>? onFingeringDragStart;
  final void Function(String id, int pageIndex, double normX, double normY)? onFingeringDragUpdate;
  final ValueChanged<String>? onFingeringDragEnd;
  final ValueChanged<String>? onFingeringDragCancel;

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
    this.fingerings = const [],
    this.showFingerings = true,
    this.isFingeringMode = false,
    this.isFingeringEraserMode = false,
    this.fingeringSizeScale = 1.0,
    this.onFingeringTap,
    this.onFingeringLongPressStart,
    this.onFingeringLongPressMove,
    this.onFingeringLongPressEnd,
    this.onFingeringDragStart,
    this.onFingeringDragUpdate,
    this.onFingeringDragEnd,
    this.onFingeringDragCancel,
  });

  @override
  State<HorizontalSheetPage> createState() => HorizontalSheetPageState();
}

class HorizontalSheetPageState extends State<HorizontalSheetPage> {
  static const double _fingeringDragLiftPx = 42.0;

  final TransformationController _transformController = TransformationController();
  Offset? _doubleTapDownPos;
  Offset? _addStartImg;
  Offset? _addEndImg;
  String? _grabbedFingeringId;
  bool _draggingFingeringActive = false;
  Offset? _dragFingerNative;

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

  (double, double, double, double)? _resolveFingeringMetrics(
    Offset localPos,
    Size viewport,
    ui.Image image,
  ) {
    final mapped = _viewportToNativeImg(localPos, viewport, image);
    if (mapped == null) return null;
    final nativeW =
        widget.pageData.width > 0 ? widget.pageData.width.toDouble() : image.width.toDouble();
    final nativeH =
        widget.pageData.height > 0 ? widget.pageData.height.toDouble() : image.height.toDouble();
    final crop = _nativeCropRect(image);
    final fitScale = math.min(viewport.width / crop.width, viewport.height / crop.height);
    final zoom = _transformController.value.getMaxScaleOnAxis();
    final pagePxW = nativeW * fitScale * zoom;
    final pagePxH = nativeH * fitScale * zoom;
    return (
      (mapped.$1.dx / math.max(1.0, nativeW)).clamp(0.0, 1.0),
      (mapped.$1.dy / math.max(1.0, nativeH)).clamp(0.0, 1.0),
      pagePxW,
      pagePxH,
    );
  }

  FingeringAnnotation? _hitTestFingering(
    Offset localPos,
    Size viewport,
    ui.Image image, {
    double radiusPx = 24.0,
  }) {
    if (!widget.showFingerings || widget.fingerings.isEmpty) return null;
    final resolved = _resolveFingeringMetrics(localPos, viewport, image);
    if (resolved == null) return null;
    final (normX, normY, pagePxW, pagePxH) = resolved;
    FingeringAnnotation? best;
    double bestDist = double.infinity;
    for (final f in widget.fingerings) {
      if (f.pageIndex != widget.pageIndex) continue;
      final dx = (f.normX - normX) * pagePxW;
      final dy = (f.normY - normY) * pagePxH;
      final d = math.sqrt(dx * dx + dy * dy);
      if (d <= radiusPx && d < bestDist) {
        bestDist = d;
        best = f;
      }
    }
    return best;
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
        final enableOuterPan = widget.mode == ReaderMode.add || _grabbedFingeringId != null;
        return Listener(
          onPointerDown: (event) {
            if (widget.mode == ReaderMode.view &&
                widget.isFingeringMode &&
                !widget.isFingeringEraserMode &&
                widget.onFingeringDragUpdate != null) {
              final hit = _hitTestFingering(event.localPosition, viewport, image);
              if (hit != null && _grabbedFingeringId != hit.id) {
                setState(() {
                  _grabbedFingeringId = hit.id;
                  _draggingFingeringActive = false;
                });
              }
            }
          },
          onPointerUp: (_) {
            if (_grabbedFingeringId != null && !_draggingFingeringActive) {
              setState(() {
                _grabbedFingeringId = null;
                _dragFingerNative = null;
              });
            }
          },
          onPointerCancel: (_) {
            if (_grabbedFingeringId != null && !_draggingFingeringActive) {
              setState(() {
                _grabbedFingeringId = null;
                _dragFingerNative = null;
              });
            }
          },
          child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onDoubleTapDown: (d) => _doubleTapDownPos = d.localPosition,
          onDoubleTap: () => _handleDoubleTap(viewport),
          onLongPressStart: (widget.mode == ReaderMode.view && widget.isFingeringMode)
              ? (d) {
                  if (_grabbedFingeringId != null && !_draggingFingeringActive) {
                    setState(() {
                      _grabbedFingeringId = null;
                      _dragFingerNative = null;
                    });
                  }
                  final resolved = _resolveFingeringMetrics(d.localPosition, viewport, image);
                  if (resolved != null) {
                    widget.onFingeringLongPressStart?.call(
                      widget.pageIndex,
                      resolved.$1,
                      resolved.$2,
                      resolved.$3,
                      resolved.$4,
                      d.globalPosition,
                    );
                  }
                }
              : null,
          onLongPressMoveUpdate: (widget.mode == ReaderMode.view && widget.isFingeringMode)
              ? (d) => widget.onFingeringLongPressMove?.call(d.globalPosition)
              : null,
          onLongPressEnd: (widget.mode == ReaderMode.view && widget.isFingeringMode)
              ? (d) => widget.onFingeringLongPressEnd?.call(d.globalPosition)
              : null,
          onPanStart: enableOuterPan
              ? (d) {
                  if (widget.mode == ReaderMode.add) {
                    final mapped = _viewportToNativeImg(d.localPosition, viewport, image);
                    if (mapped != null) {
                      setState(() {
                        _addStartImg = mapped.$1;
                        _addEndImg = mapped.$1;
                      });
                    }
                    return;
                  }
                  final dragId = _grabbedFingeringId;
                  if (dragId != null) {
                    _draggingFingeringActive = true;
                    widget.onFingeringDragStart?.call(dragId);
                    final fingerMapped = _viewportToNativeImg(d.localPosition, viewport, image);
                    final lifted = Offset(
                      d.localPosition.dx,
                      d.localPosition.dy - _fingeringDragLiftPx,
                    );
                    final resolved = _resolveFingeringMetrics(lifted, viewport, image) ??
                        _resolveFingeringMetrics(d.localPosition, viewport, image);
                    setState(() => _dragFingerNative = fingerMapped?.$1);
                    if (resolved != null) {
                      widget.onFingeringDragUpdate
                          ?.call(dragId, widget.pageIndex, resolved.$1, resolved.$2);
                    }
                  }
                }
              : null,
          onPanUpdate: enableOuterPan
              ? (d) {
                  if (widget.mode == ReaderMode.add) {
                    final mapped = _viewportToNativeImg(d.localPosition, viewport, image);
                    if (mapped != null && _addStartImg != null) {
                      setState(() => _addEndImg = mapped.$1);
                    }
                    return;
                  }
                  final dragId = _grabbedFingeringId;
                  if (dragId != null && _draggingFingeringActive) {
                    final fingerMapped = _viewportToNativeImg(d.localPosition, viewport, image);
                    final lifted = Offset(
                      d.localPosition.dx,
                      d.localPosition.dy - _fingeringDragLiftPx,
                    );
                    final resolved = _resolveFingeringMetrics(lifted, viewport, image) ??
                        _resolveFingeringMetrics(d.localPosition, viewport, image);
                    setState(() => _dragFingerNative = fingerMapped?.$1);
                    if (resolved != null) {
                      widget.onFingeringDragUpdate
                          ?.call(dragId, widget.pageIndex, resolved.$1, resolved.$2);
                    }
                  }
                }
              : null,
          onPanCancel: enableOuterPan
              ? () {
                  if (widget.mode == ReaderMode.add) {
                    if (_addStartImg != null || _addEndImg != null) {
                      setState(() {
                        _addStartImg = null;
                        _addEndImg = null;
                      });
                    }
                    return;
                  }
                  final dragId = _grabbedFingeringId;
                  final wasActive = _draggingFingeringActive;
                  setState(() {
                    _grabbedFingeringId = null;
                    _draggingFingeringActive = false;
                    _dragFingerNative = null;
                  });
                  if (dragId != null && wasActive) {
                    widget.onFingeringDragCancel?.call(dragId);
                  }
                }
              : null,
          onPanEnd: enableOuterPan
              ? (_) {
                  if (widget.mode == ReaderMode.add) {
                    final s = _addStartImg;
                    final e = _addEndImg;
                    setState(() {
                      _addStartImg = null;
                      _addEndImg = null;
                    });
                    if (s != null && e != null) {
                      final r = Rect.fromPoints(s, e);
                      if (r.width >= 4 && r.height >= 4) {
                        final fracX =
                            ((r.center.dx - cropNative.left) / math.max(1.0, cropNative.width))
                                .clamp(0.0, 1.0);
                        widget.onAddBoxDrawn(widget.pageIndex, r, fracX);
                      }
                    }
                    return;
                  }
                  final dragId = _grabbedFingeringId;
                  final wasActive = _draggingFingeringActive;
                  setState(() {
                    _grabbedFingeringId = null;
                    _draggingFingeringActive = false;
                    _dragFingerNative = null;
                  });
                  if (dragId != null && wasActive) {
                    widget.onFingeringDragEnd?.call(dragId);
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
            if (widget.isFingeringMode && widget.onFingeringTap != null) {
              final resolved = _resolveFingeringMetrics(details.localPosition, viewport, image);
              if (resolved != null) {
                widget.onFingeringTap!(
                  widget.pageIndex,
                  resolved.$1,
                  resolved.$2,
                  resolved.$3,
                  resolved.$4,
                );
                return;
              }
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
          child: IgnorePointer(
            // InteractiveViewer's inner ScaleGestureRecognizer wins the gesture arena even with
            // panEnabled: false; bypass it in Add Mode or while dragging a fingering.
            ignoring: enableOuterPan,
            child: InteractiveViewer(
              transformationController: _transformController,
              panEnabled: !enableOuterPan,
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
                        fitScale: math.min(
                          viewport.width / math.max(1.0, cropNative.width),
                          viewport.height / math.max(1.0, cropNative.height),
                        ),
                        selectedFeature: widget.selectedFeature,
                        addRectNative: (_addStartImg != null && _addEndImg != null)
                            ? Rect.fromPoints(_addStartImg!, _addEndImg!)
                            : null,
                        nativeWidth: nativeW,
                        nativeHeight: nativeH,
                        pageIndex: widget.pageIndex,
                        fingerings: widget.fingerings,
                        showFingerings: widget.showFingerings,
                        isFingeringMode: widget.isFingeringMode,
                        isFingeringEraserMode: widget.isFingeringEraserMode,
                        fingeringSizeScale: widget.fingeringSizeScale,
                        draggingFingeringId: _draggingFingeringActive ? _grabbedFingeringId : null,
                        dragFingerNative: _draggingFingeringActive ? _dragFingerNative : null,
                      ),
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

class _HorizontalPageOverlayPainter extends CustomPainter {
  final ui.Image image;
  final Rect sourceRect;
  final Rect cropNative;
  final double fitScale;
  final CmusicFeature? selectedFeature;
  final Rect? _selectedRectSnapshot;
  final Offset? _selectedCenterSnapshot;
  final Rect? addRectNative;
  final double nativeWidth;
  final double nativeHeight;
  final int pageIndex;
  final List<FingeringAnnotation> fingerings;
  final bool showFingerings;
  final bool isFingeringMode;
  final bool isFingeringEraserMode;
  final double fingeringSizeScale;
  final String? draggingFingeringId;
  final Offset? dragFingerNative;

  _HorizontalPageOverlayPainter({
    required this.image,
    required this.sourceRect,
    required this.cropNative,
    required this.fitScale,
    required this.selectedFeature,
    required this.addRectNative,
    required this.nativeWidth,
    required this.nativeHeight,
    required this.pageIndex,
    required this.fingerings,
    required this.showFingerings,
    required this.isFingeringMode,
    this.isFingeringEraserMode = false,
    this.fingeringSizeScale = 1.0,
    this.draggingFingeringId,
    this.dragFingerNative,
  })  : _selectedRectSnapshot = selectedFeature?.rect,
        _selectedCenterSnapshot = selectedFeature?.center.toOffset();

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || sourceRect.isEmpty) return;
    canvas.drawImageRect(image, sourceRect, Offset.zero & size, Paint()..filterQuality = FilterQuality.low);

    // Compensate for FittedBox downscale so fingerings & selection hairlines stay crisp
    // and readable in logical viewport pixels instead of shrinking to 5–8 px on phones.
    final invScale = 1.0 / math.max(0.05, fitScale);

    if (showFingerings && fingerings.isNotEmpty) {
      final logicalFontSize = (cropNative.width * fitScale * 0.024).clamp(12.0, 24.0);
      final nativeFontSize = logicalFontSize * invScale;
      for (final f in fingerings) {
        if (f.pageIndex != pageIndex) continue;
        final pt = Offset(
          f.normX * nativeWidth - cropNative.left,
          f.normY * nativeHeight - cropNative.top,
        );
        if (pt.dx < -30 * invScale ||
            pt.dx > size.width + 30 * invScale ||
            pt.dy < -30 * invScale ||
            pt.dy > size.height + 30 * invScale) {
          continue;
        }
        final isDragging = draggingFingeringId == f.id;
        final dragAnchor = (isDragging && dragFingerNative != null)
            ? Offset(
                dragFingerNative!.dx - cropNative.left,
                dragFingerNative!.dy - cropNative.top,
              )
            : null;
        FingeringOverlayRenderer.paintFingering(
          canvas,
          screenCenter: pt,
          annotation: f,
          fontSize: nativeFontSize,
          sizeScale: fingeringSizeScale,
          maxFontSize: 200.0,
          borderStrokeWidth: 1.15 * invScale,
          highlightEditable: isFingeringMode,
          isEraserMode: isFingeringEraserMode,
          isDragging: isDragging,
          dragAnchorScreen: dragAnchor,
        );
      }
    }

    if (selectedFeature != null) {
      final f = selectedFeature!;
      final r = f.rect.shift(Offset(-cropNative.left, -cropNative.top));
      final c = f.center.toOffset() - Offset(cropNative.left, cropNative.top);
      canvas.drawRect(r, Paint()..color = const Color(0x2200E5FF));
      canvas.drawRect(
        r.inflate(2.0 * invScale),
        Paint()
          ..color = const Color(0xFF00E5FF)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2 * invScale,
      );
      final crossPaint = Paint()
        ..color = const Color(0xFFFF4081)
        ..strokeWidth = 2.0 * invScale;
      final arm = 8.0 * invScale;
      canvas.drawLine(Offset(c.dx - arm, c.dy), Offset(c.dx + arm, c.dy), crossPaint);
      canvas.drawLine(Offset(c.dx, c.dy - arm), Offset(c.dx, c.dy + arm), crossPaint);
    }

    if (addRectNative != null) {
      final r = addRectNative!.shift(Offset(-cropNative.left, -cropNative.top));
      canvas.drawRect(r, Paint()..color = const Color(0x2800E676));
      canvas.drawRect(
        r,
        Paint()
          ..color = const Color(0xFF00E676)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2 * invScale,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HorizontalPageOverlayPainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.sourceRect != sourceRect ||
        oldDelegate.fitScale != fitScale ||
        oldDelegate.selectedFeature != selectedFeature ||
        oldDelegate._selectedRectSnapshot != _selectedRectSnapshot ||
        oldDelegate._selectedCenterSnapshot != _selectedCenterSnapshot ||
        oldDelegate.addRectNative != addRectNative ||
        oldDelegate.fingerings != fingerings ||
        oldDelegate.showFingerings != showFingerings ||
        oldDelegate.isFingeringMode != isFingeringMode ||
        oldDelegate.isFingeringEraserMode != isFingeringEraserMode ||
        oldDelegate.fingeringSizeScale != fingeringSizeScale ||
        oldDelegate.draggingFingeringId != draggingFingeringId ||
        oldDelegate.dragFingerNative != dragFingerNative;
  }
}
