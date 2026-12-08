import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/image_edit.dart';

/// 合成一张纯色测试图 PNG。
Future<Uint8List> _solidPng(int w, int h, Color color) async {
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..color = color,
  );
  // 左上角画一个白点，作为方向标记，验证旋转/裁剪确实生效。
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 4, 4),
    Paint()..color = const Color(0xFFFFFFFF),
  );
  final img = await rec.endRecording().toImage(w, h);
  final data = await img.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

Future<ui.Image> _decode(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  return (await codec.getNextFrame()).image;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('geometry', () {
    test('rotatedSize swaps for odd quarter turns', () {
      expect(rotatedSize(const Size(100, 50), 0), const Size(100, 50));
      expect(rotatedSize(const Size(100, 50), 1), const Size(50, 100));
      expect(rotatedSize(const Size(100, 50), 2), const Size(100, 50));
      expect(rotatedSize(const Size(100, 50), 3), const Size(50, 100));
      expect(rotatedSize(const Size(100, 50), -1), const Size(50, 100));
    });

    test('aspectCrop centers the largest rect of the aspect', () {
      // 16:9 source, want 1:1 -> full height, half-ish width centered.
      final r = aspectCrop(const Size(1600, 900), 1.0);
      expect(r.top, 0);
      expect(r.bottom, 1);
      expect(r.width, closeTo(900 / 1600, 0.001));
      expect(r.left, closeTo((1 - 900 / 1600) / 2, 0.001));
      // 9:16 portrait crop from landscape.
      final p = aspectCrop(const Size(1600, 900), 9 / 16);
      expect(p.height, 1);
      expect(p.width, closeTo((900 * 9 / 16) / 1600, 0.001));
      // null aspect = full frame.
      expect(aspectCrop(const Size(1600, 900), null),
          const Rect.fromLTRB(0, 0, 1, 1));
    });

    test('clampCrop keeps rect inside and non-degenerate', () {
      final r = clampCrop(const Rect.fromLTRB(-0.5, 0.2, 1.4, 0.9));
      expect(r.left, 0);
      expect(r.right, 1);
      expect(r.width >= 0.05, isTrue);
      final tiny = clampCrop(const Rect.fromLTRB(0.5, 0.5, 0.51, 0.51));
      expect(tiny.width >= 0.05, isTrue);
      expect(tiny.height >= 0.05, isTrue);
    });
  });

  group('render pipeline', () {
    test('rotate 90 swaps output dimensions', () async {
      final src = await _solidPng(120, 60, const Color(0xFF336699));
      final out = await renderBaseImage(src, quarterTurns: 1);
      final img = await _decode(out);
      expect(img.width, 60);
      expect(img.height, 120);
    });

    test('crop halves the width', () async {
      final src = await _solidPng(120, 60, const Color(0xFF336699));
      final out = await renderBaseImage(
        src,
        crop: const Rect.fromLTRB(0, 0, 0.5, 1),
      );
      final img = await _decode(out);
      expect(img.width, 60);
      expect(img.height, 60);
    });

    test('final render with mosaic + stroke changes pixels, keeps size',
        () async {
      final src = await _solidPng(120, 60, const Color(0xFF336699));
      final edit = ImageEditState();
      edit.mosaicRects.add(const MosaicRect(Rect.fromLTRB(0, 0, 0.5, 1)));
      edit.annotations.add(StrokeAnnotation(
        const [Offset(0.1, 0.9), Offset(0.9, 0.9)],
        colorValue: 0xFFFF0000,
        widthNorm: 0.03,
      ));
      final out = await renderFinalImage(src, edit, watermark: false);
      final img = await _decode(out);
      expect(img.width, 120);
      expect(img.height, 60);
      final raw = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      final px = raw!.buffer.asUint8List();
      // 笔迹终点附近应出现红色像素（原图是蓝灰色）。
      var sawRed = false;
      for (var i = 0; i < px.length; i += 4) {
        if (px[i] > 200 && px[i + 1] < 80 && px[i + 2] < 80) {
          sawRed = true;
          break;
        }
      }
      expect(sawRed, isTrue);
    });
  });
}
