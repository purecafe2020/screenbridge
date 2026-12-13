import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// 竖屏智能填充：把竖屏（或任意非目标比例）画面扩展到目标比例
/// （默认 16:9），两侧/上下用「模糊背景」或「镜像延伸」补齐，
/// 前景完整居中、等比缩放，绝不硬拉伸变形。
///
/// 可行性边界（如实）：
/// - 图片（封面/分享卡/切片封面帧）：纯 Dart + dart:ui Canvas
///   即可合成，[smartFillImageBytes] 已实现，输出 PNG。
/// - 视频（推流/切片）：当前管线是 H.264/AAC remux，不解码、
///   不重编码，无法逐帧合成填充画面。本文件提供几何决策
///   （[planSmartFill]）与源尺寸探测（[parseSpsDimensions]），
///   上层据此如实提示；真合成需要转码管线（服务器版/后续
///   编码器接入），不在此处假装实现。
enum SmartFillMode {
  /// 关闭：原样输出（竖屏推竖屏，平台自行处理黑边）。
  off,

  /// 模糊填充：画面放大铺满 + 高斯模糊 + 轻压暗作背景。
  blur,

  /// 镜像填充：画面向两侧/上下镜像平铺延伸，接缝处连续。
  mirror;

  static SmartFillMode fromName(String? name) => switch (name) {
        'blur' => SmartFillMode.blur,
        'mirror' => SmartFillMode.mirror,
        _ => SmartFillMode.off,
      };
}

/// 填充几何里的矩形（逻辑像素，double 精度；画布尺寸取偶数，
/// 与视频编码的偶数宽高要求对齐，图片路径同样适用）。
class SmartFillRect {
  const SmartFillRect(this.left, this.top, this.width, this.height);
  final double left;
  final double top;
  final double width;
  final double height;
  double get right => left + width;
  double get bottom => top + height;
  @override
  String toString() => 'Rect($left,$top ${width}x$height)';
}

/// 一块镜像平铺：把整幅源画面画进 [rect]，按 flip 镜像。
/// 相邻块翻转状态交替，保证与前景接缝处像素连续。
class MirrorTile {
  const MirrorTile(this.rect, {this.flipX = false, this.flipY = false});
  final SmartFillRect rect;
  final bool flipX;
  final bool flipY;
}

/// 一次填充的完整几何决策（纯逻辑，可单测）。
class SmartFillLayout {
  const SmartFillLayout({
    required this.mode,
    required this.srcWidth,
    required this.srcHeight,
    required this.canvasWidth,
    required this.canvasHeight,
    required this.foreground,
    required this.backgroundCover,
    required this.mirrorTiles,
    required this.needsFill,
  });

  final SmartFillMode mode;
  final int srcWidth;
  final int srcHeight;

  /// 输出画布尺寸（偶数）。不需要填充时等于源尺寸。
  final int canvasWidth;
  final int canvasHeight;

  /// 前景（源画面完整、等比）落位。宽高比恒等于源宽高比。
  final SmartFillRect foreground;

  /// 模糊模式背景：源画面 cover 铺满画布的落位（超出部分裁掉）。
  final SmartFillRect backgroundCover;

  /// 镜像模式平铺块（不含前景本身）；其他模式为空。
  final List<MirrorTile> mirrorTiles;

  /// 是否真的需要填充（模式开启且源比例与目标比例明显不同）。
  final bool needsFill;

  bool get isVertical => srcHeight > srcWidth;
  double get srcAspect => srcWidth / srcHeight;
}

int _evenRound(double v) {
  final r = v.round();
  return r.isEven ? r : r + 1;
}

int _evenFloor(int v) => v.isEven ? v : v - 1;

/// 几何决策：源 [srcWidth]x[srcHeight] 填到 [targetAspect]
/// （默认 16:9）。画布不放大超过源尺寸（不无谓升采样），
/// 且封顶 [maxCanvasWidth]x[maxCanvasHeight]（默认 1920x1080）。
SmartFillLayout planSmartFill({
  required int srcWidth,
  required int srcHeight,
  required SmartFillMode mode,
  double targetAspect = 16 / 9,
  int maxCanvasWidth = 1920,
  int maxCanvasHeight = 1080,
}) {
  if (srcWidth <= 0 || srcHeight <= 0) {
    throw ArgumentError('源尺寸必须为正: ${srcWidth}x$srcHeight');
  }
  final srcAspect = srcWidth / srcHeight;
  final full = SmartFillRect(0, 0, srcWidth.toDouble(), srcHeight.toDouble());
  // 比例已接近目标（1% 内）或关闭：不填充，原样。
  if (mode == SmartFillMode.off ||
      (srcAspect - targetAspect).abs() / targetAspect < 0.01) {
    return SmartFillLayout(
      mode: mode,
      srcWidth: srcWidth,
      srcHeight: srcHeight,
      canvasWidth: srcWidth,
      canvasHeight: srcHeight,
      foreground: full,
      backgroundCover: full,
      mirrorTiles: const [],
      needsFill: false,
    );
  }

  final int canvasW;
  final int canvasH;
  final SmartFillRect fg;
  if (srcAspect < targetAspect) {
    // 竖屏/窄画面：高度为准，两侧补齐（pillarbox）。
    var h = _evenFloor(math.min(srcHeight, maxCanvasHeight));
    if (h < 2) h = 2;
    var w = _evenRound(h * targetAspect);
    if (w > maxCanvasWidth) {
      w = _evenFloor(maxCanvasWidth);
      h = _evenRound(w / targetAspect);
    }
    canvasW = w;
    canvasH = h;
    final fgW = canvasH * srcAspect;
    fg = SmartFillRect((canvasW - fgW) / 2, 0, fgW, canvasH.toDouble());
  } else {
    // 超宽画面：宽度为准，上下补齐（letterbox）。
    var w = _evenFloor(math.min(srcWidth, maxCanvasWidth));
    if (w < 2) w = 2;
    var h = _evenRound(w / targetAspect);
    if (h > maxCanvasHeight) {
      h = _evenFloor(maxCanvasHeight);
      w = _evenRound(h * targetAspect);
    }
    canvasW = w;
    canvasH = h;
    final fgH = canvasW / srcAspect;
    fg = SmartFillRect(0, (canvasH - fgH) / 2, canvasW.toDouble(), fgH);
  }

  final coverScale = math.max(canvasW / srcWidth, canvasH / srcHeight);
  final coverW = srcWidth * coverScale;
  final coverH = srcHeight * coverScale;
  final cover = SmartFillRect(
      (canvasW - coverW) / 2, (canvasH - coverH) / 2, coverW, coverH);

  final tiles = <MirrorTile>[];
  if (mode == SmartFillMode.mirror) {
    if (srcAspect < targetAspect) {
      // 向左右镜像平铺；第 k 块（k 从 1 起）奇数块翻转，
      // 与前景相邻的块翻转后接缝像素与前景边缘一致。
      for (var k = 1;; k++) {
        final left = fg.left - k * fg.width;
        if (left + fg.width <= 0) break;
        tiles.add(MirrorTile(
          SmartFillRect(left, 0, fg.width, fg.height),
          flipX: k.isOdd,
        ));
      }
      for (var k = 1;; k++) {
        final left = fg.right + (k - 1) * fg.width;
        if (left >= canvasW) break;
        tiles.add(MirrorTile(
          SmartFillRect(left, 0, fg.width, fg.height),
          flipX: k.isOdd,
        ));
      }
    } else {
      for (var k = 1;; k++) {
        final top = fg.top - k * fg.height;
        if (top + fg.height <= 0) break;
        tiles.add(MirrorTile(
          SmartFillRect(0, top, fg.width, fg.height),
          flipY: k.isOdd,
        ));
      }
      for (var k = 1;; k++) {
        final top = fg.bottom + (k - 1) * fg.height;
        if (top >= canvasH) break;
        tiles.add(MirrorTile(
          SmartFillRect(0, top, fg.width, fg.height),
          flipY: k.isOdd,
        ));
      }
    }
  }

  return SmartFillLayout(
    mode: mode,
    srcWidth: srcWidth,
    srcHeight: srcHeight,
    canvasWidth: canvasW,
    canvasHeight: canvasH,
    foreground: fg,
    backgroundCover: cover,
    mirrorTiles: tiles,
    needsFill: true,
  );
}

/// 图片智能填充：解码 [imageBytes]（PNG/JPEG/WebP 等引擎支持的
/// 格式）→ 按 [mode] 合成到目标比例 → PNG 字节。
/// 不需要填充（关闭/比例已合）时原样返回入参，不重编码。
/// [blurSigma] 为空时按画布宽自动取（约宽/20，夹在 24~72）。
Future<Uint8List> smartFillImageBytes(
  Uint8List imageBytes, {
  required SmartFillMode mode,
  double targetAspect = 16 / 9,
  int maxCanvasWidth = 1920,
  int maxCanvasHeight = 1080,
  double? blurSigma,
  double blurDarken = 0.25,
}) async {
  if (mode == SmartFillMode.off) return imageBytes;
  final codec = await ui.instantiateImageCodec(imageBytes);
  final frame = await codec.getNextFrame();
  final img = frame.image;
  try {
    final layout = planSmartFill(
      srcWidth: img.width,
      srcHeight: img.height,
      mode: mode,
      targetAspect: targetAspect,
      maxCanvasWidth: maxCanvasWidth,
      maxCanvasHeight: maxCanvasHeight,
    );
    if (!layout.needsFill) return imageBytes;

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final srcRect =
        ui.Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble());
    ui.Rect r(SmartFillRect x) =>
        ui.Rect.fromLTWH(x.left, x.top, x.width, x.height);

    if (mode == SmartFillMode.blur) {
      final sigma =
          blurSigma ?? (layout.canvasWidth / 20).clamp(24.0, 72.0).toDouble();
      canvas.drawImageRect(
        img,
        srcRect,
        r(layout.backgroundCover),
        ui.Paint()
          ..filterQuality = ui.FilterQuality.low
          ..imageFilter = ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
      );
      if (blurDarken > 0) {
        canvas.drawRect(
          ui.Rect.fromLTWH(0, 0, layout.canvasWidth.toDouble(),
              layout.canvasHeight.toDouble()),
          ui.Paint()
            ..color = ui.Color.fromRGBO(0, 0, 0, blurDarken.clamp(0, 1)),
        );
      }
    } else {
      // 镜像平铺：逐块裁剪到画布内，翻转后绘制整幅源画面。
      final canvasRect = ui.Rect.fromLTWH(
          0, 0, layout.canvasWidth.toDouble(), layout.canvasHeight.toDouble());
      for (final tile in layout.mirrorTiles) {
        final dst = r(tile.rect);
        if (!dst.overlaps(canvasRect)) continue;
        canvas.save();
        canvas.clipRect(dst.intersect(canvasRect));
        canvas.translate(
          tile.flipX ? dst.right : dst.left,
          tile.flipY ? dst.bottom : dst.top,
        );
        canvas.scale(tile.flipX ? -1 : 1, tile.flipY ? -1 : 1);
        canvas.drawImageRect(
          img,
          srcRect,
          ui.Rect.fromLTWH(0, 0, dst.width, dst.height),
          ui.Paint()..filterQuality = ui.FilterQuality.medium,
        );
        canvas.restore();
      }
    }

    // 前景：完整、等比、居中，永不拉伸。
    canvas.drawImageRect(
      img,
      srcRect,
      r(layout.foreground),
      ui.Paint()..filterQuality = ui.FilterQuality.high,
    );

    final picture = recorder.endRecording();
    final out = await picture.toImage(layout.canvasWidth, layout.canvasHeight);
    try {
      final data = await out.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) {
        throw StateError('smart fill PNG encode failed');
      }
      return data.buffer.asUint8List();
    } finally {
      out.dispose();
    }
  } finally {
    img.dispose();
  }
}

/// 从 H.264 SPS 解析画面尺寸（编码尺寸，已扣 frame cropping）。
/// [sps] 可带 NAL 头（0x67…，MP4 avcC / Annex-B 常见形态）
/// 或为裸 RBSP。解析失败/字段异常返回 null，不猜。
/// 注意：不处理 VUI 里的 sample aspect ratio（非方像素源的
/// 显示比例可能不同），填充决策按编码尺寸走。
({int width, int height})? parseSpsDimensions(Uint8List sps) {
  try {
    var bytes = sps;
    if (bytes.isNotEmpty && (bytes[0] & 0x1F) == 7) {
      bytes = Uint8List.sublistView(bytes, 1);
    }
    if (bytes.length < 4) return null;
    // RBSP 去防竞争字节：00 00 03 -> 00 00
    final rbsp = BytesBuilder();
    var zeros = 0;
    for (final b in bytes) {
      if (zeros >= 2 && b == 0x03) {
        zeros = 0;
        continue;
      }
      rbsp.addByte(b);
      zeros = b == 0 ? zeros + 1 : 0;
    }
    final r = _BitReader(rbsp.toBytes());
    final profile = r.u(8);
    r.u(8); // constraint flags
    r.u(8); // level
    r.ue(); // seq_parameter_set_id
    var chromaFormatIdc = 1;
    var separateColourPlane = false;
    const highProfiles = {
      100,
      110,
      122,
      244,
      44,
      83,
      86,
      118,
      128,
      138,
      139,
      134,
      135,
    };
    if (highProfiles.contains(profile)) {
      chromaFormatIdc = r.ue();
      if (chromaFormatIdc == 3) separateColourPlane = r.u(1) == 1;
      r.ue(); // bit_depth_luma_minus8
      r.ue(); // bit_depth_chroma_minus8
      r.u(1); // qpprime_y_zero_transform_bypass_flag
      if (r.u(1) == 1) {
        // seq_scaling_matrix_present：逐表跳过（x264 默认不写，
        // 但专业编码器可能写；跳不过就如实返回 null）。
        var count = chromaFormatIdc != 3 ? 8 : 12;
        if (const {128, 138, 139, 134, 135}.contains(profile)) {
          count += chromaFormatIdc != 3 ? 4 : 6;
        }
        for (var i = 0; i < count; i++) {
          if (r.u(1) == 1) {
            _skipScalingList(r, i < 6 ? 16 : 64);
          }
        }
      }
    }
    r.ue(); // log2_max_frame_num_minus4
    final pocType = r.ue();
    if (pocType == 0) {
      r.ue(); // log2_max_pic_order_cnt_lsb_minus4
    } else if (pocType == 1) {
      r.u(1); // delta_pic_order_always_zero_flag
      r.se(); // offset_for_non_ref_pic
      r.se(); // offset_for_top_to_bottom_field
      final cycle = r.ue();
      for (var i = 0; i < cycle; i++) {
        r.se();
      }
    }
    r.ue(); // max_num_ref_frames
    r.u(1); // gaps_in_frame_num_value_allowed_flag
    final widthMbs = r.ue() + 1;
    final heightMapUnits = r.ue() + 1;
    final frameMbsOnly = r.u(1) == 1;
    if (!frameMbsOnly) r.u(1); // mb_adaptive_frame_field_flag
    r.u(1); // direct_8x8_inference_flag
    var cropL = 0, cropR = 0, cropT = 0, cropB = 0;
    if (r.u(1) == 1) {
      cropL = r.ue();
      cropR = r.ue();
      cropT = r.ue();
      cropB = r.ue();
    }
    final frameHeightFactor = frameMbsOnly ? 1 : 2;
    final int cropUnitX;
    final int cropUnitY;
    if (chromaFormatIdc == 0 || separateColourPlane) {
      cropUnitX = 1;
      cropUnitY = frameHeightFactor;
    } else {
      // SubWidthC/SubHeightC: 4:2:0=2/2, 4:2:2=2/1, 4:4:4=1/1
      final subW = chromaFormatIdc == 3 ? 1 : 2;
      final subH = chromaFormatIdc == 1 ? 2 : 1;
      cropUnitX = subW;
      cropUnitY = subH * frameHeightFactor;
    }
    final width = widthMbs * 16 - (cropL + cropR) * cropUnitX;
    final height =
        frameHeightFactor * heightMapUnits * 16 - (cropT + cropB) * cropUnitY;
    if (width <= 0 || height <= 0 || width > 16384 || height > 16384) {
      return null;
    }
    return (width: width, height: height);
  } catch (_) {
    return null;
  }
}

void _skipScalingList(_BitReader r, int size) {
  var lastScale = 8;
  var nextScale = 8;
  for (var j = 0; j < size; j++) {
    if (nextScale != 0) {
      final delta = r.se();
      nextScale = (lastScale + delta + 256) % 256;
    }
    lastScale = nextScale == 0 ? lastScale : nextScale;
  }
}

class _BitReader {
  _BitReader(this._bytes);
  final Uint8List _bytes;
  int _pos = 0; // bit position

  int u(int n) {
    var v = 0;
    for (var i = 0; i < n; i++) {
      final byteIndex = _pos >> 3;
      if (byteIndex >= _bytes.length) {
        throw const FormatException('SPS truncated');
      }
      final bit = (_bytes[byteIndex] >> (7 - (_pos & 7))) & 1;
      v = (v << 1) | bit;
      _pos++;
    }
    return v;
  }

  int ue() {
    var zeros = 0;
    while (u(1) == 0) {
      zeros++;
      if (zeros > 31) throw const FormatException('SPS ue overflow');
    }
    return zeros == 0 ? 0 : (1 << zeros) - 1 + u(zeros);
  }

  int se() {
    final codeNum = ue();
    return codeNum.isOdd ? (codeNum + 1) >> 1 : -(codeNum >> 1);
  }
}
