import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../core/image_edit.dart';
import '../core/l10n.dart';

/// 编辑成品：字节 + 落盘路径（分享流程需要路径）。
class EditedImage {
  const EditedImage(this.bytes, this.path);
  final Uint8List bytes;
  final String path;
}

enum _Mode { crop, draw, mosaic }

enum _DrawTool { pen, rect, arrow, text }

/// 图片编辑器（v0.16）：裁剪/旋转/翻转 → 标注 → 马赛克 → 导出（水印在导出时合成）。
/// 坐标与渲染约定见 core/image_edit.dart：标注与马赛克都基于「底图」归一化坐标。
class ImageEditorPage extends StatefulWidget {
  const ImageEditorPage({super.key, required this.sourceBytes});

  final Uint8List sourceBytes;

  static Future<EditedImage?> show(BuildContext context, Uint8List sourceBytes) {
    return Navigator.of(context).push<EditedImage>(
      MaterialPageRoute(
        builder: (_) => ImageEditorPage(sourceBytes: sourceBytes),
      ),
    );
  }

  @override
  State<ImageEditorPage> createState() => _ImageEditorPageState();
}

class _ImageEditorPageState extends State<ImageEditorPage> {
  final ImageEditState _edit = ImageEditState();

  Uint8List? _stageBytes; // 旋转/翻转后、未裁剪的预览
  Size _stageSize = Size.zero;
  Uint8List? _baseBytes; // 已烘焙的底图（裁剪后）
  Size _baseSize = Size.zero;
  bool _baseStale = true;

  _Mode _mode = _Mode.crop;
  _DrawTool _drawTool = _DrawTool.pen;
  int _colorValue = 0xFFFF3B30;
  double _widthNorm = 0.014;
  bool _mosaicBrush = true;
  double _brushRadius = 0.05;

  // 手势进行时状态
  List<Offset>? _strokePoints;
  Offset? _dragStart;
  Offset? _dragNow;
  int? _cropHandle; // 0=移动 1=左上 2=右上 3=左下 4=右下
  Rect? _cropAtDragStart;
  Offset? _dragStartNorm;

  bool _busy = true;

  static const _colors = [
    0xFFFF3B30, // 红
    0xFFFFCC00, // 黄
    0xFFFFFFFF, // 白
    0xFF000000, // 黑
    0xFF34C759, // 绿
    0xFF0A84FF, // 蓝
  ];

  @override
  void initState() {
    super.initState();
    _stageBytes = widget.sourceBytes;
    _decodeSize(widget.sourceBytes).then((s) {
      if (!mounted) return;
      setState(() {
        _stageSize = s;
        _busy = false;
      });
    });
  }

  Future<Size> _decodeSize(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    return Size(frame.image.width.toDouble(), frame.image.height.toDouble());
  }

  Rect get _cropRect => _edit.crop ?? const Rect.fromLTRB(0, 0, 1, 1);

  // ---------------------------------------------------------------------------
  // 裁剪/旋转
  // ---------------------------------------------------------------------------

  Future<bool> _confirmClearMarks(String action) async {
    if (!_edit.hasMarks) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(S.tr('{a}会清除已做的标注和马赛克，继续吗？', {'a': action})),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(S.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('继续')),
          ),
        ],
      ),
    );
    if (ok == true) {
      _edit.annotations.clear();
      _edit.mosaicRects.clear();
      _edit.mosaicStrokes.clear();
      return true;
    }
    return false;
  }

  Future<void> _applyRotation(int deltaTurns, {bool flip = false}) async {
    if (!await _confirmClearMarks(S.tr('旋转'))) return;
    setState(() => _busy = true);
    _edit.quarterTurns += deltaTurns;
    if (flip) _edit.flipH = !_edit.flipH;
    _edit.crop = null;
    final bytes = await renderBaseImage(
      widget.sourceBytes,
      quarterTurns: _edit.quarterTurns,
      flipH: _edit.flipH,
    );
    final size = await _decodeSize(bytes);
    if (!mounted) return;
    setState(() {
      _stageBytes = bytes;
      _stageSize = size;
      _baseStale = true;
      _busy = false;
    });
  }

  void _setAspect(double? aspect) {
    setState(() {
      _edit.crop = aspect == null && _edit.crop == null
          ? null
          : aspectCrop(_stageSize, aspect);
      _baseStale = true;
    });
  }

  // ---------------------------------------------------------------------------
  // 底图烘焙与导出
  // ---------------------------------------------------------------------------

  Future<void> _ensureBase() async {
    if (_baseBytes != null && !_baseStale) return;
    setState(() => _busy = true);
    final bytes = await renderBaseImage(
      widget.sourceBytes,
      quarterTurns: _edit.quarterTurns,
      flipH: _edit.flipH,
      crop: _edit.crop,
    );
    final size = await _decodeSize(bytes);
    if (!mounted) return;
    setState(() {
      _baseBytes = bytes;
      _baseSize = size;
      _baseStale = false;
      _busy = false;
    });
  }

  Future<void> _switchMode(_Mode mode) async {
    if (mode == _mode) return;
    if (mode != _Mode.crop && _baseStale && _edit.hasMarks) {
      // 底图变了但已有标注：切回标注类模式前先确认清除。
      if (!await _confirmClearMarks(S.tr('修改裁剪'))) return;
    }
    setState(() => _mode = mode);
    if (mode != _Mode.crop) await _ensureBase();
  }

  Future<void> _finish() async {
    setState(() => _busy = true);
    await _ensureBase();
    final png = await renderFinalImage(_baseBytes!, _edit);
    final dir = await getTemporaryDirectory();
    final file = File(
      '${dir.path}${Platform.pathSeparator}edited_${DateTime.now().millisecondsSinceEpoch}.png',
    );
    await file.writeAsBytes(png);
    if (!mounted) return;
    Navigator.of(context).pop(EditedImage(png, file.path));
  }

  void _undo() {
    setState(() {
      if (_mode == _Mode.draw && _edit.annotations.isNotEmpty) {
        _edit.annotations.removeLast();
      } else if (_mode == _Mode.mosaic) {
        if (_edit.mosaicStrokes.isNotEmpty) {
          _edit.mosaicStrokes.removeLast();
        } else if (_edit.mosaicRects.isNotEmpty) {
          _edit.mosaicRects.removeLast();
        }
      }
    });
  }

  // ---------------------------------------------------------------------------
  // 手势（坐标：显示框内的归一化坐标）
  // ---------------------------------------------------------------------------

  Offset _norm(Offset local, Size box) =>
      Offset((local.dx / box.width).clamp(0.0, 1.0), (local.dy / box.height).clamp(0.0, 1.0));

  void _onPanStart(DragStartDetails d, Size box) {
    final p = _norm(d.localPosition, box);
    if (_mode == _Mode.crop) {
      final r = _cropRect;
      const e = 0.06;
      int handle = 0;
      if ((p.dx - r.left).abs() < e && (p.dy - r.top).abs() < e) {
        handle = 1;
      } else if ((p.dx - r.right).abs() < e && (p.dy - r.top).abs() < e) {
        handle = 2;
      } else if ((p.dx - r.left).abs() < e && (p.dy - r.bottom).abs() < e) {
        handle = 3;
      } else if ((p.dx - r.right).abs() < e && (p.dy - r.bottom).abs() < e) {
        handle = 4;
      }
      _cropHandle = handle;
      _cropAtDragStart = r;
      _dragStartNorm = p;
    } else if (_mode == _Mode.draw) {
      if (_drawTool == _DrawTool.pen) {
        _strokePoints = [p];
      } else if (_drawTool == _DrawTool.text) {
        _addTextAt(p);
      } else {
        _dragStart = p;
        _dragNow = p;
      }
    } else {
      if (_mosaicBrush) {
        _strokePoints = [p];
      } else {
        _dragStart = p;
        _dragNow = p;
      }
    }
    setState(() {});
  }

  void _onPanUpdate(DragUpdateDetails d, Size box) {
    final p = _norm(d.localPosition, box);
    if (_mode == _Mode.crop) {
      final start = _cropAtDragStart;
      final s = _dragStartNorm;
      if (start == null || s == null) return;
      final dx = p.dx - s.dx;
      final dy = p.dy - s.dy;
      Rect r = start;
      switch (_cropHandle) {
        case 0:
          r = start.translate(
            dx.clamp(-start.left, 1 - start.right),
            dy.clamp(-start.top, 1 - start.bottom),
          );
          break;
        case 1:
          r = Rect.fromLTRB(start.left + dx, start.top + dy, start.right, start.bottom);
          break;
        case 2:
          r = Rect.fromLTRB(start.left, start.top + dy, start.right + dx, start.bottom);
          break;
        case 3:
          r = Rect.fromLTRB(start.left + dx, start.top, start.right, start.bottom + dy);
          break;
        case 4:
          r = Rect.fromLTRB(start.left, start.top, start.right + dx, start.bottom + dy);
          break;
      }
      setState(() {
        _edit.crop = clampCrop(r);
        _baseStale = true;
      });
    } else if (_mode == _Mode.draw) {
      if (_drawTool == _DrawTool.pen) {
        _strokePoints?.add(p);
      } else {
        _dragNow = p;
      }
      setState(() {});
    } else {
      if (_mosaicBrush) {
        _strokePoints?.add(p);
      } else {
        _dragNow = p;
      }
      setState(() {});
    }
  }

  void _onPanEnd(DragEndDetails d) {
    if (_mode == _Mode.draw) {
      if (_drawTool == _DrawTool.pen && _strokePoints != null) {
        _edit.annotations.add(StrokeAnnotation(
          List.of(_strokePoints!),
          colorValue: _colorValue,
          widthNorm: _widthNorm,
        ));
      } else if (_dragStart != null && _dragNow != null) {
        if (_drawTool == _DrawTool.rect) {
          _edit.annotations.add(RectAnnotation(
            Rect.fromPoints(_dragStart!, _dragNow!),
            colorValue: _colorValue,
            widthNorm: _widthNorm,
          ));
        } else if (_drawTool == _DrawTool.arrow) {
          _edit.annotations.add(ArrowAnnotation(
            _dragStart!,
            _dragNow!,
            colorValue: _colorValue,
            widthNorm: _widthNorm,
          ));
        }
      }
    } else if (_mode == _Mode.mosaic) {
      if (_mosaicBrush && _strokePoints != null) {
        _edit.mosaicStrokes.add(MosaicStroke(List.of(_strokePoints!), _brushRadius));
      } else if (_dragStart != null && _dragNow != null) {
        _edit.mosaicRects.add(MosaicRect(Rect.fromPoints(_dragStart!, _dragNow!)));
      }
    }
    _strokePoints = null;
    _dragStart = null;
    _dragNow = null;
    _cropHandle = null;
    setState(() {});
  }

  Future<void> _addTextAt(Offset p) async {
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('添加文字')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(hintText: S.tr('输入要标注的文字')),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.tr('取消'))),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: Text(S.tr('添加')),
          ),
        ],
      ),
    );
    if (text != null && text.isNotEmpty && mounted) {
      setState(() {
        _edit.annotations.add(TextAnnotation(
          p,
          text,
          colorValue: _colorValue,
          sizeNorm: 0.045,
        ));
      });
    }
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(S.tr('编辑图片')),
        actions: [
          IconButton(
            onPressed: _busy ? null : _undo,
            icon: const Icon(Icons.undo),
            tooltip: S.tr('撤销'),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton(
              onPressed: _busy ? null : _finish,
              child: Text(S.tr('完成')),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(child: _previewArea()),
          _modeBar(),
          _toolBar(),
        ],
      ),
    );
  }

  Widget _previewArea() {
    if (_busy || _stageBytes == null) {
      return const Center(child: CircularProgressIndicator(color: Colors.white));
    }
    final inCrop = _mode == _Mode.crop;
    final bytes = inCrop ? _stageBytes! : (_baseBytes ?? _stageBytes!);
    final size = inCrop ? _stageSize : (_baseBytes != null ? _baseSize : _stageSize);
    if (size == Size.zero) {
      return const Center(child: CircularProgressIndicator(color: Colors.white));
    }
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final scale = (constraints.maxWidth / size.width)
            .clamp(0.0, constraints.maxHeight / size.height);
        final disp = Size(size.width * scale, size.height * scale);
        return Center(
          child: SizedBox(
            width: disp.width,
            height: disp.height,
            child: Stack(
              children: [
                Positioned.fill(child: Image.memory(bytes, fit: BoxFit.fill)),
                Positioned.fill(
                  child: CustomPaint(
                    painter: _OverlayPainter(
                      mode: _mode,
                      cropRect: _cropRect,
                      edit: _edit,
                      strokePoints: _strokePoints,
                      dragStart: _dragStart,
                      dragNow: _dragNow,
                      drawTool: _drawTool,
                      mosaicBrush: _mosaicBrush,
                      colorValue: _colorValue,
                      widthNorm: _widthNorm,
                      brushRadius: _brushRadius,
                    ),
                  ),
                ),
                Positioned.fill(
                  child: GestureDetector(
                    onPanStart: (d) => _onPanStart(d, disp),
                    onPanUpdate: (d) => _onPanUpdate(d, disp),
                    onPanEnd: _onPanEnd,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _modeBar() {
    Widget tab(_Mode m, IconData icon, String label) {
      final active = _mode == m;
      return Expanded(
        child: TextButton.icon(
          onPressed: () => _switchMode(m),
          icon: Icon(icon, color: active ? Colors.amber : Colors.white70, size: 20),
          label: Text(label,
              style: TextStyle(color: active ? Colors.amber : Colors.white70)),
        ),
      );
    }

    return Container(
      color: Colors.grey.shade900,
      child: Row(
        children: [
          tab(_Mode.crop, Icons.crop, S.tr('裁剪')),
          tab(_Mode.draw, Icons.edit_outlined, S.tr('标注')),
          tab(_Mode.mosaic, Icons.blur_on, S.tr('马赛克')),
        ],
      ),
    );
  }

  Widget _toolBar() {
    return Container(
      color: Colors.grey.shade900,
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
      child: switch (_mode) {
        _Mode.crop => _cropTools(),
        _Mode.draw => _drawTools(),
        _Mode.mosaic => _mosaicTools(),
      },
    );
  }

  Widget _cropTools() {
    Widget chip(String label, double? aspect) => Padding(
          padding: const EdgeInsets.only(right: 8),
          child: ChoiceChip(
            label: Text(label),
            selected: false,
            onSelected: (_) => _setAspect(aspect),
          ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            chip(S.tr('自由'), null),
            chip('16:9', 16 / 9),
            chip('9:16', 9 / 16),
            chip('1:1', 1),
            chip('4:3', 4 / 3),
          ]),
        ),
        Row(
          children: [
            TextButton.icon(
              onPressed: () => _applyRotation(1),
              icon: const Icon(Icons.rotate_right, color: Colors.white70),
              label: Text(S.tr('旋转'), style: const TextStyle(color: Colors.white70)),
            ),
            TextButton.icon(
              onPressed: () => _applyRotation(0, flip: true),
              icon: const Icon(Icons.flip, color: Colors.white70),
              label: Text(S.tr('翻转'), style: const TextStyle(color: Colors.white70)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _drawTools() {
    Widget tool(_DrawTool t, IconData icon, String label) {
      final active = _drawTool == t;
      return Padding(
        padding: const EdgeInsets.only(right: 8),
        child: ChoiceChip(
          avatar: Icon(icon, size: 16),
          label: Text(label),
          selected: active,
          onSelected: (_) => setState(() => _drawTool = t),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            tool(_DrawTool.pen, Icons.gesture, S.tr('画笔')),
            tool(_DrawTool.rect, Icons.crop_square, S.tr('方框')),
            tool(_DrawTool.arrow, Icons.arrow_outward, S.tr('箭头')),
            tool(_DrawTool.text, Icons.text_fields, S.tr('文字')),
          ]),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            ..._colors.map((c) => Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: GestureDetector(
                    onTap: () => setState(() => _colorValue = c),
                    child: Container(
                      width: 26,
                      height: 26,
                      decoration: BoxDecoration(
                        color: Color(c),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: _colorValue == c ? Colors.amber : Colors.white24,
                          width: _colorValue == c ? 3 : 1,
                        ),
                      ),
                    ),
                  ),
                )),
            Expanded(
              child: Slider(
                value: _widthNorm,
                min: 0.006,
                max: 0.035,
                onChanged: (v) => setState(() => _widthNorm = v),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _mosaicTools() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          ChoiceChip(
            avatar: const Icon(Icons.brush, size: 16),
            label: Text(S.tr('涂抹')),
            selected: _mosaicBrush,
            onSelected: (_) => setState(() => _mosaicBrush = true),
          ),
          const SizedBox(width: 8),
          ChoiceChip(
            avatar: const Icon(Icons.crop_square, size: 16),
            label: Text(S.tr('框选')),
            selected: !_mosaicBrush,
            onSelected: (_) => setState(() => _mosaicBrush = false),
          ),
          if (_mosaicBrush)
            Expanded(
              child: Slider(
                value: _brushRadius,
                min: 0.02,
                max: 0.12,
                onChanged: (v) => setState(() => _brushRadius = v),
              ),
            ),
        ]),
        const SizedBox(height: 4),
        Text(
          S.tr('涂抹或框选要遮挡的人脸、账号、聊天记录等隐私区域'),
          style: const TextStyle(color: Colors.white54, fontSize: 12),
        ),
      ],
    );
  }
}

/// 预览叠加层：裁剪框 / 进行中的笔迹 / 已确认标注与马赛克的近似预览
/// （马赛克用半透明深色表示覆盖范围，导出时才是真像素化）。
class _OverlayPainter extends CustomPainter {
  _OverlayPainter({
    required this.mode,
    required this.cropRect,
    required this.edit,
    required this.strokePoints,
    required this.dragStart,
    required this.dragNow,
    required this.drawTool,
    required this.mosaicBrush,
    required this.colorValue,
    required this.widthNorm,
    required this.brushRadius,
  });

  final _Mode mode;
  final Rect cropRect;
  final ImageEditState edit;
  final List<Offset>? strokePoints;
  final Offset? dragStart;
  final Offset? dragNow;
  final _DrawTool drawTool;
  final bool mosaicBrush;
  final int colorValue;
  final double widthNorm;
  final double brushRadius;

  @override
  void paint(Canvas canvas, Size size) {
    Offset n(Offset p) => Offset(p.dx * size.width, p.dy * size.height);
    if (mode == _Mode.crop) {
      final r = Rect.fromLTRB(
        cropRect.left * size.width,
        cropRect.top * size.height,
        cropRect.right * size.width,
        cropRect.bottom * size.height,
      );
      final outside = Path()
        ..addRect(Offset.zero & size)
        ..addRect(r);
      outside.fillType = PathFillType.evenOdd;
      canvas.drawPath(outside, Paint()..color = Colors.black.withValues(alpha: 0.55));
      canvas.drawRect(
        r,
        Paint()
          ..color = Colors.white
          ..strokeWidth = 1.5
          ..style = PaintingStyle.stroke,
      );
      final handle = Paint()..color = Colors.amber;
      for (final c in [r.topLeft, r.topRight, r.bottomLeft, r.bottomRight]) {
        canvas.drawCircle(c, 7, handle);
      }
      return;
    }

    // 马赛克覆盖预览
    final mosaicPaint = Paint()..color = Colors.black.withValues(alpha: 0.45);
    for (final mr in edit.mosaicRects) {
      canvas.drawRect(
        Rect.fromLTRB(
          mr.rect.left * size.width,
          mr.rect.top * size.height,
          mr.rect.right * size.width,
          mr.rect.bottom * size.height,
        ),
        mosaicPaint,
      );
    }
    void mosaicStroke(List<Offset> pts, double radius) {
      final p = Paint()
        ..color = Colors.black.withValues(alpha: 0.45)
        ..strokeWidth = radius * 2 * size.width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      if (pts.length == 1) {
        canvas.drawCircle(n(pts.first), radius * size.width, mosaicPaint);
        return;
      }
      final path = Path()..moveTo(n(pts.first).dx, n(pts.first).dy);
      for (final pt in pts.skip(1)) {
        path.lineTo(n(pt).dx, n(pt).dy);
      }
      canvas.drawPath(path, p);
    }

    for (final ms in edit.mosaicStrokes) {
      mosaicStroke(ms.points, ms.radiusNorm);
    }

    // 标注预览（与 core 渲染同一套几何，简化实现）
    void stroke(List<Offset> pts, Color color, double wNorm) {
      if (pts.isEmpty) return;
      final p = Paint()
        ..color = color
        ..strokeWidth = wNorm * size.width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      if (pts.length == 1) {
        canvas.drawCircle(n(pts.first), wNorm * size.width / 2,
            Paint()..color = color);
        return;
      }
      final path = Path()..moveTo(n(pts.first).dx, n(pts.first).dy);
      for (final pt in pts.skip(1)) {
        path.lineTo(n(pt).dx, n(pt).dy);
      }
      canvas.drawPath(path, p);
    }

    for (final a in edit.annotations) {
      if (a is StrokeAnnotation) {
        stroke(a.points, a.color, a.widthNorm);
      } else if (a is RectAnnotation) {
        canvas.drawRect(
          Rect.fromLTRB(
            a.rect.left * size.width,
            a.rect.top * size.height,
            a.rect.right * size.width,
            a.rect.bottom * size.height,
          ),
          Paint()
            ..color = a.color
            ..strokeWidth = a.widthNorm * size.width
            ..style = PaintingStyle.stroke,
        );
      } else if (a is ArrowAnnotation) {
        canvas.drawLine(
          n(a.from),
          n(a.to),
          Paint()
            ..color = a.color
            ..strokeWidth = a.widthNorm * size.width
            ..strokeCap = StrokeCap.round,
        );
      } else if (a is TextAnnotation) {
        final tp = TextPainter(
          text: TextSpan(
            text: a.text,
            style: TextStyle(
              color: a.color,
              fontSize: a.sizeNorm * size.width,
              fontWeight: FontWeight.w700,
            ),
          ),
          textDirection: TextDirection.ltr,
        );
        tp.layout(maxWidth: size.width * 0.9);
        tp.paint(canvas, n(a.position));
      }
    }

    // 进行中的手势
    if (strokePoints != null && strokePoints!.isNotEmpty) {
      if (mode == _Mode.mosaic && mosaicBrush) {
        mosaicStroke(strokePoints!, brushRadius);
      } else if (mode == _Mode.draw && drawTool == _DrawTool.pen) {
        stroke(strokePoints!, Color(colorValue), widthNorm);
      }
    }
    if (dragStart != null && dragNow != null) {
      final r = Rect.fromPoints(n(dragStart!), n(dragNow!));
      if (mode == _Mode.mosaic && !mosaicBrush) {
        canvas.drawRect(r, mosaicPaint);
      } else if (mode == _Mode.draw && drawTool == _DrawTool.rect) {
        canvas.drawRect(
          r,
          Paint()
            ..color = Color(colorValue)
            ..strokeWidth = widthNorm * size.width
            ..style = PaintingStyle.stroke,
        );
      } else if (mode == _Mode.draw && drawTool == _DrawTool.arrow) {
        canvas.drawLine(
          n(dragStart!),
          n(dragNow!),
          Paint()
            ..color = Color(colorValue)
            ..strokeWidth = widthNorm * size.width
            ..strokeCap = StrokeCap.round,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _OverlayPainter old) => true;
}
