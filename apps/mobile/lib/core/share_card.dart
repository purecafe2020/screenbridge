import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 分享卡片：把截图 + 一句文案拼成竖版卡片（适配朋友圈/小红书/微博）。
///
/// 画面完整显示、不裁切（用户明确偏好）：按画面原始比例缩放进卡片上半部，
/// 下半部留一条文案区。截图本身已带浅水印，这里不再重复打水印。
class ShareCard {
  ShareCard._();

  /// [imageBytes] 是已打水印的截图；[caption] 是用户可编辑的文案。
  /// 返回卡片的 PNG 字节。
  static Future<Uint8List> build(
    Uint8List imageBytes,
    String caption, {
    String brand = 'ScreenBridge',
  }) async {
    final codec = await ui.instantiateImageCodec(imageBytes);
    final frame = await codec.getNextFrame();
    final img = frame.image;

    const cardWidth = 1080.0;
    const captionAreaH = 360.0;
    const pad = 48.0;

    // 画面按比例缩放进卡片上半部，完整显示不裁切
    const availW = cardWidth - pad * 2;
    final scale = availW / img.width;
    final drawW = img.width * scale;
    final drawH = img.height * scale;
    final imageAreaH = drawH + pad; // 画面 + 上下留白
    final cardHeight = imageAreaH + captionAreaH;

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);

    // 背景
    canvas.drawRect(
      Rect.fromLTWH(0, 0, cardWidth, cardHeight),
      Paint()..color = const Color(0xFF121212),
    );

    // 画面（居中、完整、不裁切）
    canvas.drawImageRect(
      img,
      Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
      Rect.fromLTWH((cardWidth - drawW) / 2, pad / 2, drawW, drawH),
      Paint()..filterQuality = FilterQuality.high,
    );

    // 文案区
    const textStyle = TextStyle(
      color: Colors.white,
      fontSize: 46,
      height: 1.35,
      fontWeight: FontWeight.w500,
    );
    const brandStyle = TextStyle(
      color: Color(0xFF3DDC97),
      fontSize: 30,
      fontWeight: FontWeight.w600,
    );
    final captionPainter = TextPainter(
      text: TextSpan(text: caption.trim().isEmpty ? ' ' : caption.trim(), style: textStyle),
      maxLines: 5,
      ellipsis: '…',
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: availW);

    final brandPainter = TextPainter(
      text: TextSpan(text: brand, style: brandStyle),
      textDirection: TextDirection.ltr,
    )..layout();

    var y = imageAreaH + 16;
    captionPainter.paint(canvas, Offset(pad, y));
    y += captionPainter.height + 24;
    brandPainter.paint(canvas, Offset(pad, y));

    final picture = recorder.endRecording();
    final out = await picture.toImage(cardWidth.toInt(), cardHeight.toInt());
    final byteData = await out.toByteData(format: ui.ImageByteFormat.png);
    return byteData!.buffer.asUint8List();
  }
}
