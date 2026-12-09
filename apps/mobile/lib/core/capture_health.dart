import 'dart:typed_data';
import 'dart:ui' as ui;

/// 截图健康检查：识别「黑屏帧」。
///
/// 受 DRM/HDCP 或安全窗口保护的大屏内容，screencap 只能得到近乎全黑
/// 的画面——这是系统级保护，本工具不绕过。能做的是：识别出来、如实
/// 告诉用户原因、并给出替代路径（同一内容的源流解析），而不是把一张
/// 黑图当作成功交付。阈值定得极低（平均亮度 <6 且最亮点 <24），正常
/// 的夜景/暗场面不会误报；带字幕或台标的画面也不会误报。
class CaptureHealth {
  CaptureHealth._();

  /// 纯像素判定（可测）。[rgbaSamples] 为 RGBA 字节序列（可已抽样）。
  static bool isBlackFrame(List<int> rgbaSamples) {
    if (rgbaSamples.length < 4) return false;
    var sum = 0;
    var maxLum = 0;
    var n = 0;
    for (var i = 0; i + 2 < rgbaSamples.length; i += 4) {
      final lum = (rgbaSamples[i] * 299 +
              rgbaSamples[i + 1] * 587 +
              rgbaSamples[i + 2] * 114) ~/
          1000;
      sum += lum;
      if (lum > maxLum) maxLum = lum;
      n++;
    }
    if (n == 0) return false;
    return sum / n < 6 && maxLum < 24;
  }

  /// 解码 PNG 缩小后判定是否为黑屏帧；任何异常都按「不是黑帧」处理，
  /// 宁可放行也不能误杀正常截图。
  static Future<bool> isBlackPng(Uint8List png) async {
    try {
      final codec = await ui.instantiateImageCodec(png, targetWidth: 48);
      final frame = await codec.getNextFrame();
      final bd = await frame.image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (bd == null) return false;
      return isBlackFrame(bd.buffer.asUint8List());
    } catch (_) {
      return false;
    }
  }
}
