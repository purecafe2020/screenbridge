import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/capture_health.dart';
import 'package:screenbridge_mobile/core/profile.dart';
import 'package:screenbridge_mobile/core/share_card.dart';

Future<Uint8List> solidPng(int w, int h, Color color) async {
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..color = color,
  );
  final img = await rec.endRecording().toImage(w, h);
  final data = await img.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

void main() {
  group('CaptureHealth 黑屏帧判定', () {
    test('全黑采样 → 黑帧', () {
      expect(CaptureHealth.isBlackFrame(List<int>.filled(48 * 48 * 4, 0)),
          isTrue);
    });
    test('有亮像素 → 不是黑帧（字幕/台标场景）', () {
      final s = List<int>.filled(400, 0);
      s[0] = 255;
      s[1] = 255;
      s[2] = 255;
      expect(CaptureHealth.isBlackFrame(s), isFalse);
    });
    test('暗但可见的画面（亮度约 40）→ 不是黑帧', () {
      final s = <int>[];
      for (var i = 0; i < 100; i++) {
        s.addAll([40, 40, 40, 255]);
      }
      expect(CaptureHealth.isBlackFrame(s), isFalse);
    });
    test('空采样 → 不是黑帧', () {
      expect(CaptureHealth.isBlackFrame(const []), isFalse);
    });
    test('实图判定：纯黑 PNG 是黑帧，红色 PNG 不是', () async {
      final black = await solidPng(32, 32, Colors.black);
      final red = await solidPng(32, 32, Colors.red);
      expect(await CaptureHealth.isBlackPng(black), isTrue);
      expect(await CaptureHealth.isBlackPng(red), isFalse);
    });
  });

  group('Profile 编解码', () {
    test('往返一致；坏数据回落空', () {
      final (n, s) = Profile.decode(Profile.encode('阿明', '爱生活'));
      expect(n, '阿明');
      expect(s, '爱生活');
      final (n2, s2) = Profile.decode('not json');
      expect(n2, '');
      expect(s2, '');
    });
  });

  group('ShareCard 三种模板', () {
    test('都能生成 1080 宽卡片，署名/无署名都可', () async {
      final src = await solidPng(160, 90, Colors.teal);
      for (final style in ShareCardStyle.values) {
        final out = await ShareCard.build(
          src,
          '今晚的球赛太精彩了',
          style: style,
          author: '阿明',
          signature: '爱生活',
          date: '2026-12-10',
        );
        final codec = await ui.instantiateImageCodec(out);
        final frame = await codec.getNextFrame();
        expect(frame.image.width, 1080, reason: 'style=$style');
        expect(frame.image.height, greaterThan(200));
      }
      // 无署名：页脚只剩日期，也能生成
      final out = await ShareCard.build(src, '无署名', date: '2026-12-10');
      final codec = await ui.instantiateImageCodec(out);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, 1080);
    });

    test('不写文案、不设署名 → 原图直出，什么都不加', () async {
      final src = await solidPng(160, 90, Colors.teal);
      final out = await ShareCard.build(src, '   ', date: '2026-12-10');
      expect(identical(out, src), isTrue);
    });

    test('明确选了日期（forceCard）→ 没文案没署名也生成只带日期的卡片', () async {
      final src = await solidPng(160, 90, Colors.teal);
      final out = await ShareCard.build(
        src,
        '',
        date: '2026-12-10',
        forceCard: true,
      );
      expect(identical(out, src), isFalse);
      final codec = await ui.instantiateImageCodec(out);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, 1080);
    });

    test('隐藏日期 + 有署名 → 能生成（页脚只有署名）', () async {
      final src = await solidPng(160, 90, Colors.teal);
      final out = await ShareCard.build(src, '', author: '阿明', date: '');
      final codec = await ui.instantiateImageCodec(out);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, 1080);
    });

    test('不写文案但有署名 → 只有一条页脚，卡片明显更矮', () async {
      final src = await solidPng(160, 90, Colors.teal);
      final withCaption = await ShareCard.build(
        src,
        '有文案',
        author: '阿明',
        date: '2026-12-10',
      );
      final noCaption = await ShareCard.build(
        src,
        '',
        author: '阿明',
        date: '2026-12-10',
      );
      Future<int> heightOf(Uint8List b) async {
        final c = await ui.instantiateImageCodec(b);
        return (await c.getNextFrame()).image.height;
      }

      expect(await heightOf(noCaption), lessThan(await heightOf(withCaption)));
    });
  });
}
