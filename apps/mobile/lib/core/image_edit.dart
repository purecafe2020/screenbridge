import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'watermark.dart';

/// 图片编辑模型 + 渲染管线（v0.16 编辑全家桶的核心）。
///
/// 两段式设计，坐标系只有一个，杜绝映射错误：
/// 1. [renderBaseImage]：原图 → 旋转/翻转 → 裁剪，得到「底图」。
/// 2. [renderFinalImage]：在底图上叠加标注、马赛克，最后走统一水印出口。
/// 标注与马赛克的坐标全部是「相对底图宽高的归一化坐标」(0~1)，
/// 编辑器里用户在底图预览上画什么，导出就是什么。
///
/// 编辑器的工作流约束（与模型一致）：先定裁剪/旋转，再做标注/马赛克；
/// 改动裁剪或旋转会使已有标注失效，UI 层负责提示并清空。

/// 旋转后的尺寸（纯几何，可单测）。
Size rotatedSize(Size s, int quarterTurns) {
  final t = ((quarterTurns % 4) + 4) % 4;
  return (t == 1 || t == 3) ? Size(s.height, s.width) : s;
}

/// 把裁剪框夹回 [0,1] 并保证最小边长，避免退化区域。
Rect clampCrop(Rect r) {
  const minSide = 0.05;
  var left = r.left.clamp(0.0, 1.0 - minSide);
  var top = r.top.clamp(0.0, 1.0 - minSide);
  var right = r.right.clamp(left + minSide, 1.0);
  var bottom = r.bottom.clamp(top + minSide, 1.0);
  return Rect.fromLTRB(left, top, right, bottom);
}

/// 在 [rotated] 尺寸内按 [aspect]（宽/高，null=全图）生成居中最大裁剪框
/// （归一化坐标）。比例预设（16:9 / 9:16 / 1:1 / 4:3）都走这里。
Rect aspectCrop(Size rotated, double? aspect) {
  if (aspect == null || rotated.width <= 0 || rotated.height <= 0) {
    return const Rect.fromLTRB(0, 0, 1, 1);
  }
  final imgAspect = rotated.width / rotated.height;
  double w, h;
  if (aspect > imgAspect) {
    w = 1.0;
    h = imgAspect / aspect;
  } else {
    h = 1.0;
    w = aspect / imgAspect;
  }
  return Rect.fromLTRB((1 - w) / 2, (1 - h) / 2, (1 + w) / 2, (1 + h) / 2);
}

// ---------------------------------------------------------------------------
// 标注模型（坐标均为底图归一化坐标）
// ---------------------------------------------------------------------------

abstract class Annotation {
  Color get color;
}

class StrokeAnnotation extends Annotation {
  StrokeAnnotation(this.points, {required this.colorValue, required this.widthNorm});
  final List<Offset> points;
  final int colorValue;
  final double widthNorm; // 相对底图宽
  @override
  Color get color => Color(colorValue);
}

class RectAnnotation extends Annotation {
  RectAnnotation(this.rect, {required this.colorValue, required this.widthNorm});
  final Rect rect;
  final int colorValue;
  final double widthNorm;
  @override
  Color get color => Color(colorValue);
}

class ArrowAnnotation extends Annotation {
  ArrowAnnotation(this.from, this.to, {required this.colorValue, required this.widthNorm});
  final Offset from;
  final Offset to;
  final int colorValue;
  final double widthNorm;
  @override
  Color get color => Color(colorValue);
}

class TextAnnotation extends Annotation {
  TextAnnotation(this.position, this.text, {required this.colorValue, required this.sizeNorm});
  final Offset position; // 文字左上角
  final String text;
  final int colorValue;
  final double sizeNorm; // 字高相对底图宽
  @override
  Color get color => Color(colorValue);
}

/// 马赛克矩形区域（归一化）。
class MosaicRect {
  const MosaicRect(this.rect);
  final Rect rect;
}

/// 马赛克涂抹笔迹（归一化点列 + 笔刷半径，半径相对底图宽）。
class MosaicStroke {
  const MosaicStroke(this.points, this.radiusNorm);
  final List<Offset> points;
  final double radiusNorm;
}

class ImageEditState {
  int quarterTurns = 0;
  bool flipH = false;
  Rect? crop; // 旋转后空间的归一化裁剪框，null = 不裁
  final List<Annotation> annotations = [];
  final List<MosaicRect> mosaicRects = [];
  final List<MosaicStroke> mosaicStrokes = [];

  bool get hasMarks =>
      annotations.isNotEmpty || mosaicRects.isNotEmpty || mosaicStrokes.isNotEmpty;
}

// ---------------------------------------------------------------------------
// 渲染
// ---------------------------------------------------------------------------

Future<ui.Image> _decode(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  return frame.image;
}

Future<Uint8List> _encodePng(ui.Image image) async {
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

/// 第一段：旋转/翻转/裁剪，产出底图 PNG。
Future<Uint8List> renderBaseImage(
  Uint8List source, {
  int quarterTurns = 0,
  bool flipH = false,
  Rect? crop,
}) async {
  final src = await _decode(source);
  final srcSize = Size(src.width.toDouble(), src.height.toDouble());
  final rotSize = rotatedSize(srcSize, quarterTurns);
  final turns = ((quarterTurns % 4) + 4) % 4;

  // 先把旋转/翻转画到一张中间图上，再按裁剪框取子图，坐标最不容易错。
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec);
  canvas.translate(rotSize.width / 2, rotSize.height / 2);
  canvas.rotate(turns * math.pi / 2);
  if (flipH) canvas.scale(-1, 1);
  canvas.translate(-srcSize.width / 2, -srcSize.height / 2);
  canvas.drawImage(src, Offset.zero, Paint());
  final rotated = await rec.endRecording().toImage(
        rotSize.width.round(),
        rotSize.height.round(),
      );

  final c = crop == null ? null : clampCrop(crop);
  if (c == null || (c.left == 0 && c.top == 0 && c.right == 1 && c.bottom == 1)) {
    return _encodePng(rotated);
  }
  final srcRect = Rect.fromLTRB(
    c.left * rotated.width,
    c.top * rotated.height,
    c.right * rotated.width,
    c.bottom * rotated.height,
  );
  final rec2 = ui.PictureRecorder();
  final canvas2 = Canvas(rec2);
  canvas2.drawImageRect(
    rotated,
    srcRect,
    Rect.fromLTWH(0, 0, srcRect.width, srcRect.height),
    Paint(),
  );
  final cropped = await rec2.endRecording().toImage(
        srcRect.width.round(),
        srcRect.height.round(),
      );
  return _encodePng(cropped);
}

/// 第二段：在底图上叠加马赛克与标注，并按当前授权/偏好加水印，产出成品 PNG。
/// [watermark] 为 true 时走 [Watermark.apply] 统一出口（免费版固定水印、
/// 注册版按偏好），与截图管线行为一致。
Future<Uint8List> renderFinalImage(
  Uint8List basePng,
  ImageEditState edit, {
  bool watermark = true,
  int mosaicBlockPx = 22,
}) async {
  final base = await _decode(basePng);
  final w = base.width.toDouble();
  final h = base.height.toDouble();

  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec);
  canvas.drawImage(base, Offset.zero, Paint());

  if (edit.mosaicRects.isNotEmpty || edit.mosaicStrokes.isNotEmpty) {
    await _paintMosaic(canvas, base, edit, mosaicBlockPx);
  }
  for (final a in edit.annotations) {
    _paintAnnotation(canvas, a, w, h);
  }
  final out = await rec.endRecording().toImage(base.width, base.height);
  final png = await _encodePng(out);
  return watermark ? Watermark.apply(png) : png;
}

/// 马赛克：把底图读成像素，按块求平均色，凡块中心落入马赛克区域
/// （矩形或笔迹半径内）的块，用平均色填满——经典像素化，无采样捷径。
Future<void> _paintMosaic(
  Canvas canvas,
  ui.Image base,
  ImageEditState edit,
  int blockPx,
) async {
  final w = base.width;
  final h = base.height;
  final raw = await base.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (raw == null) return;
  final px = raw.buffer.asUint8List();
  final paint = Paint();
  for (var by = 0; by < h; by += blockPx) {
    for (var bx = 0; bx < w; bx += blockPx) {
      final cx = (bx + blockPx / 2) / w;
      final cy = (by + blockPx / 2) / h;
      if (!_inMosaic(edit, cx, cy)) continue;
      final bw = math.min(blockPx, w - bx);
      final bh = math.min(blockPx, h - by);
      var r = 0, g = 0, b = 0, n = 0;
      for (var y = by; y < by + bh; y += 2) {
        for (var x = bx; x < bx + bw; x += 2) {
          final i = (y * w + x) * 4;
          r += px[i];
          g += px[i + 1];
          b += px[i + 2];
          n++;
        }
      }
      if (n == 0) continue;
      paint.color = Color.fromARGB(255, r ~/ n, g ~/ n, b ~/ n);
      canvas.drawRect(
        Rect.fromLTWH(bx.toDouble(), by.toDouble(), bw.toDouble(), bh.toDouble()),
        paint,
      );
    }
  }
}

bool _inMosaic(ImageEditState edit, double nx, double ny) {
  for (final r in edit.mosaicRects) {
    if (r.rect.contains(Offset(nx, ny))) return true;
  }
  for (final s in edit.mosaicStrokes) {
    for (final p in s.points) {
      final dx = p.dx - nx;
      final dy = p.dy - ny;
      if (dx * dx + dy * dy <= s.radiusNorm * s.radiusNorm) return true;
    }
  }
  return false;
}

void _paintAnnotation(Canvas canvas, Annotation a, double w, double h) {
  Offset n(Offset p) => Offset(p.dx * w, p.dy * h);
  if (a is StrokeAnnotation) {
    if (a.points.isEmpty) return;
    final paint = Paint()
      ..color = a.color
      ..strokeWidth = a.widthNorm * w
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    final path = Path()..moveTo(n(a.points.first).dx, n(a.points.first).dy);
    for (final p in a.points.skip(1)) {
      path.lineTo(n(p).dx, n(p).dy);
    }
    if (a.points.length == 1) {
      canvas.drawCircle(n(a.points.first), a.widthNorm * w / 2, paint..style = PaintingStyle.fill);
    } else {
      canvas.drawPath(path, paint);
    }
  } else if (a is RectAnnotation) {
    final paint = Paint()
      ..color = a.color
      ..strokeWidth = a.widthNorm * w
      ..style = PaintingStyle.stroke;
    canvas.drawRect(
      Rect.fromLTRB(a.rect.left * w, a.rect.top * h, a.rect.right * w, a.rect.bottom * h),
      paint,
    );
  } else if (a is ArrowAnnotation) {
    final from = n(a.from);
    final to = n(a.to);
    final lw = a.widthNorm * w;
    final paint = Paint()
      ..color = a.color
      ..strokeWidth = lw
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    canvas.drawLine(from, to, paint);
    final dir = to - from;
    final len = dir.distance;
    if (len > 0) {
      final u = dir / len;
      final headLen = lw * 4;
      final headHalf = lw * 2.2;
      final basePoint = to - u * headLen;
      final perp = Offset(-u.dy, u.dx);
      final path = Path()
        ..moveTo(to.dx, to.dy)
        ..lineTo((basePoint + perp * headHalf).dx, (basePoint + perp * headHalf).dy)
        ..lineTo((basePoint - perp * headHalf).dx, (basePoint - perp * headHalf).dy)
        ..close();
      canvas.drawPath(path, Paint()..color = a.color..style = PaintingStyle.fill);
    }
  } else if (a is TextAnnotation) {
    final painter = TextPainter(
      text: TextSpan(
        text: a.text,
        style: TextStyle(
          color: a.color,
          fontSize: a.sizeNorm * w,
          fontWeight: FontWeight.w700,
          shadows: const [
            Shadow(offset: Offset(1, 1), blurRadius: 3, color: Color(0xAA000000)),
          ],
        ),
      ),
      textDirection: TextDirection.ltr,
    );
    painter.layout(maxWidth: w * 0.9);
    painter.paint(canvas, n(a.position));
  }
}
