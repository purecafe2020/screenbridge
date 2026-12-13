import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/packaging.dart';
import 'package:screenbridge_mobile/core/smart_fill.dart';

Uint8List hex(String h) => Uint8List.fromList([
      for (var i = 0; i < h.length; i += 2)
        int.parse(h.substring(i, i + 2), radix: 16),
    ]);

Future<Uint8List> makeImage(int w, int h) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(ui.Rect.fromLTWH(0, 0, w / 2, h.toDouble()),
      ui.Paint()..color = const ui.Color(0xFFFF0000));
  canvas.drawRect(ui.Rect.fromLTWH(w / 2, 0, w / 2, h.toDouble()),
      ui.Paint()..color = const ui.Color(0xFF0000FF));
  final img = await recorder.endRecording().toImage(w, h);
  final data = await img.toByteData(format: ui.ImageByteFormat.png);
  img.dispose();
  return data!.buffer.asUint8List();
}

Future<({int w, int h, Uint8List rgba})> decode(Uint8List png) async {
  final codec = await ui.instantiateImageCodec(png);
  final frame = await codec.getNextFrame();
  final data = await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final out = (
    w: frame.image.width,
    h: frame.image.height,
    rgba: data!.buffer.asUint8List(),
  );
  frame.image.dispose();
  return out;
}

({int r, int g, int b}) pixel(
    ({int w, int h, Uint8List rgba}) img, int x, int y) {
  final i = (y * img.w + x) * 4;
  return (r: img.rgba[i], g: img.rgba[i + 1], b: img.rgba[i + 2]);
}

void main() {
  group('planSmartFill 几何', () {
    test('竖屏 720x1280 模糊填充到 1920x1080，前景等比不拉伸', () {
      final l = planSmartFill(
          srcWidth: 720, srcHeight: 1280, mode: SmartFillMode.blur);
      expect(l.needsFill, isTrue);
      expect(l.isVertical, isTrue);
      expect(l.canvasWidth, 1920);
      expect(l.canvasHeight, 1080);
      expect(l.foreground.height, 1080);
      expect(l.foreground.width, closeTo(607.5, 0.01));
      expect(l.foreground.left, closeTo(656.25, 0.01));
      // 前景宽高比恒等于源比例（无硬拉伸）
      expect(
          l.foreground.width / l.foreground.height, closeTo(720 / 1280, 1e-9));
      // 模糊背景 cover 铺满画布
      expect(l.backgroundCover.width, greaterThanOrEqualTo(1920));
      expect(l.backgroundCover.height, greaterThanOrEqualTo(1080));
      expect(l.mirrorTiles, isEmpty);
    });

    test('竖屏镜像填充：平铺覆盖两侧、相邻翻转交替', () {
      final l = planSmartFill(
          srcWidth: 720, srcHeight: 1280, mode: SmartFillMode.mirror);
      expect(l.mirrorTiles, isNotEmpty);
      final leftTiles =
          l.mirrorTiles.where((t) => t.rect.right <= l.foreground.left + 1);
      final rightTiles =
          l.mirrorTiles.where((t) => t.rect.left >= l.foreground.right - 1);
      expect(leftTiles.any((t) => t.rect.left <= 0), isTrue);
      expect(rightTiles.any((t) => t.rect.right >= l.canvasWidth), isTrue);
      // 紧贴前景的块必须翻转（接缝连续），再外一块不翻转
      final sortedLeft = leftTiles.toList()
        ..sort((a, b) => b.rect.left.compareTo(a.rect.left));
      expect(sortedLeft.first.flipX, isTrue);
      if (sortedLeft.length > 1) {
        expect(sortedLeft[1].flipX, isFalse);
      }
      expect(l.mirrorTiles.every((t) => !t.flipY), isTrue);
    });

    test('超宽 2560x1080 上下补齐（letterbox）', () {
      final l = planSmartFill(
          srcWidth: 2560, srcHeight: 1080, mode: SmartFillMode.mirror);
      expect(l.canvasWidth, 1920);
      expect(l.canvasHeight, 1080);
      expect(l.foreground.width, 1920);
      expect(l.foreground.height, closeTo(810, 0.01));
      expect(l.foreground.top, closeTo(135, 0.01));
      expect(l.mirrorTiles.every((t) => t.flipY && !t.flipX), isTrue);
    });

    test('小竖屏不升采样：360x640 画布高仍 640', () {
      final l = planSmartFill(
          srcWidth: 360, srcHeight: 640, mode: SmartFillMode.blur);
      expect(l.canvasHeight, 640);
      expect(l.canvasWidth, 1138);
      expect(l.foreground.height, 640);
    });

    test('关闭 / 已是 16:9 不填充', () {
      final off = planSmartFill(
          srcWidth: 720, srcHeight: 1280, mode: SmartFillMode.off);
      expect(off.needsFill, isFalse);
      expect(off.canvasWidth, 720);
      final wide = planSmartFill(
          srcWidth: 1920, srcHeight: 1080, mode: SmartFillMode.blur);
      expect(wide.needsFill, isFalse);
    });

    test('非法尺寸抛错', () {
      expect(
          () => planSmartFill(
              srcWidth: 0, srcHeight: 100, mode: SmartFillMode.blur),
          throwsArgumentError);
    });
  });

  group('smartFillImageBytes 合成', () {
    test('模糊填充输出 16:9 PNG，前景原色、两侧为模糊背景', () async {
      final src = await makeImage(90, 160);
      final out = await smartFillImageBytes(src, mode: SmartFillMode.blur);
      final img = await decode(out);
      expect(img.w, 284);
      expect(img.h, 160);
      // 前景左半（x≈110）仍是红
      final fg = pixel(img, 110, 80);
      expect(fg.r, greaterThan(200));
      expect(fg.b, lessThan(60));
      // 左侧填充区是左缘红色的模糊放大+压暗（非纯红），
      // 右侧同理为压暗的蓝
      final side = pixel(img, 10, 80);
      expect(side.r, inInclusiveRange(120, 230));
      expect(side.b, lessThan(60));
      final sideR = pixel(img, 274, 80);
      expect(sideR.b, inInclusiveRange(120, 230));
      expect(sideR.r, lessThan(60));
    });

    test('镜像填充：前景左缘外侧镜像出红色', () async {
      final src = await makeImage(90, 160);
      final out = await smartFillImageBytes(src, mode: SmartFillMode.mirror);
      final img = await decode(out);
      expect(img.w, 284);
      // 前景 x∈[97,187]，左半红；x=90 在镜像块内对应前景左缘附近
      final mirrored = pixel(img, 90, 80);
      expect(mirrored.r, greaterThan(200));
      expect(mirrored.b, lessThan(60));
      // 前景右半仍蓝
      final fgRight = pixel(img, 170, 80);
      expect(fgRight.b, greaterThan(200));
    });

    test('关闭/已合比例原样返回不重编码', () async {
      final src = await makeImage(90, 160);
      expect(
          await smartFillImageBytes(src, mode: SmartFillMode.off), same(src));
      final wide = await makeImage(160, 90);
      expect(await smartFillImageBytes(wide, mode: SmartFillMode.blur),
          same(wide));
    });
  });

  group('parseSpsDimensions', () {
    test('真实 x264 SPS：720x1280 与 1920x1080', () {
      // ffmpeg libx264 生成的 SPS（VM 上验证过尺寸）
      expect(
          parseSpsDimensions(
              hex('6764001facd940b40a1b0110000003001000000303c0f1831960')),
          (width: 720, height: 1280));
      expect(
          parseSpsDimensions(
              hex('67640028acd940780227e5c044000003000400000300f03c60c658')),
          (width: 1920, height: 1080));
    });

    test('垃圾/截断输入返回 null 不猜', () {
      expect(parseSpsDimensions(Uint8List.fromList([0x67, 0x64])), isNull);
      expect(parseSpsDimensions(Uint8List.fromList([1, 2, 3, 4, 5])), isNull);
      expect(parseSpsDimensions(Uint8List(0)), isNull);
    });
  });

  group('PackagingSettings 填充/配乐持久化', () {
    test('JSON 往返 + 旧 JSON 默认关闭/无配乐', () {
      final s = PackagingSettings(
          smartFillMode: SmartFillMode.mirror, bgmPath: '/x/bgm.m4a');
      final back = PackagingSettings.fromJson(s.toJson());
      expect(back.smartFillMode, SmartFillMode.mirror);
      expect(back.bgmPath, '/x/bgm.m4a');
      final legacy = PackagingSettings.fromJson({'nickname': 'a'});
      expect(legacy.smartFillMode, SmartFillMode.off);
      expect(legacy.bgmPath, '');
      final bad = PackagingSettings.fromJson({'smartFill': 'nonsense'});
      expect(bad.smartFillMode, SmartFillMode.off);
    });
  });
}
