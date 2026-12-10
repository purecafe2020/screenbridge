import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

/// 分享卡模板风格。设计原则：内容是主角，署名是用户自己的名字，
/// 不再默认打产品大名——用户愿意分享的是自己的内容，不是广告。
enum ShareCardStyle {
  /// 极简白：白底、深色字，干净清爽（默认）。
  light,

  /// 幻影：用截图自身的高斯模糊做背景，画面浮在上面，氛围感强。
  blur,

  /// 经典黑：原来的深色风格，收敛后的版本。
  dark,
}

/// 模板选择会被记住（存应用私有目录）。
class ShareCardPrefs {
  ShareCardPrefs._();

  static const String _file = '.sb_card_style';
  static ShareCardStyle style = ShareCardStyle.light;

  static Future<File> _f() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}$_file');
  }

  static Future<void> load() async {
    try {
      final f = await _f();
      if (!f.existsSync()) return;
      final name = (await f.readAsString()).trim();
      for (final v in ShareCardStyle.values) {
        if (v.name == name) style = v;
      }
    } catch (_) {}
  }

  static Future<void> save(ShareCardStyle s) async {
    style = s;
    try {
      await (await _f()).writeAsString(s.name);
    } catch (_) {}
  }
}

/// 分享卡片：截图 + 文案 + 用户署名，拼成竖版卡片。
/// 画面完整显示、不裁切（既定偏好）；截图本身已带浅水印，卡片不重复打。
class ShareCard {
  ShareCard._();

  static String _today() {
    final n = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${n.year}-${p(n.month)}-${p(n.day)}';
  }

  /// [author]/[signature] 来自个人资料（「我的」里可改）；都为空时
  /// 页脚只显示日期，不出现任何产品名。
  /// [date] 为空串 = 不显示日期；null = 今天。
  /// [forceCard]：用户在分享面板里明确选了日期时传 true——这本身就是
  /// 一种输入，即使没文案没署名也生成只带日期的卡片。
  static Future<Uint8List> build(
    Uint8List imageBytes,
    String caption, {
    ShareCardStyle style = ShareCardStyle.light,
    String author = '',
    String signature = '',
    String? date,
    bool forceCard = false,
  }) async {
    // 没写文案、也没设署名、也没明确选日期 → 不生成卡片，原图直出。
    // 写了文案时，文字只出现在画面下方的文案区，永远不压画面本体。
    final footerPeek = [
      author.trim(),
      signature.trim(),
    ].where((s) => s.isNotEmpty).join('  ·  ');
    if (!forceCard && caption.trim().isEmpty && footerPeek.isEmpty) {
      return imageBytes;
    }
    final dateStr = date ?? _today();

    final codec = await ui.instantiateImageCodec(imageBytes);
    final frame = await codec.getNextFrame();
    final img = frame.image;

    const cardWidth = 1080.0;
    const pad = 48.0;
    const availW = cardWidth - pad * 2;
    final scale = availW / img.width;
    final drawW = img.width * scale;
    final drawH = img.height * scale;

    final dark = style == ShareCardStyle.dark;
    final onDark = dark || style == ShareCardStyle.blur;
    final captionColor =
        onDark ? const Color(0xFFF5F5F5) : const Color(0xFF1F1F1F);
    final authorColor = onDark ? Colors.white : const Color(0xFF111111);
    final dateColor =
        onDark ? const Color(0xFF9E9E9E) : const Color(0xFFB0B0B0);
    final bgColor = dark
        ? const Color(0xFF121212)
        : (style == ShareCardStyle.light
            ? Colors.white
            : const Color(0xFF1A1A1A));

    final hasCaption = caption.trim().isNotEmpty;
    final captionPainter = TextPainter(
      text: TextSpan(
        text: hasCaption ? caption.trim() : ' ',
        style: TextStyle(
          color: captionColor,
          fontSize: 46,
          height: 1.35,
          fontWeight: FontWeight.w500,
        ),
      ),
      maxLines: 4,
      ellipsis: '…',
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: availW);

    final datePainter = TextPainter(
      text: TextSpan(
        text: dateStr,
        style: TextStyle(color: dateColor, fontSize: 26),
      ),
      textDirection: TextDirection.ltr,
    )..layout();

    final footerLeft = [
      author.trim(),
      signature.trim(),
    ].where((s) => s.isNotEmpty).join('  ·  ');
    final footerPainter = TextPainter(
      text: TextSpan(
        text: footerLeft,
        style: TextStyle(
          color: authorColor,
          fontSize: 31,
          fontWeight: FontWeight.w600,
        ),
      ),
      maxLines: 1,
      ellipsis: '…',
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: availW - datePainter.width - 24);

    const gap = 36.0;
    const footerH = 44.0;
    final imageAreaH = pad + drawH;
    // 没文案时不留文案区（只剩一条署名页脚），不空占版面；
    // 署名和日期都没有时页脚整行收起
    final captionBlockH = hasCaption ? gap + captionPainter.height + 20 : gap;
    final footerBlockH =
        (footerLeft.isEmpty && dateStr.isEmpty) ? 0.0 : footerH;
    final cardHeight = imageAreaH + captionBlockH + footerBlockH + pad;

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);

    // 背景
    if (style == ShareCardStyle.blur) {
      // 截图自身放大铺满 + 高斯模糊 + 压暗，画面本体浮在上面不裁切
      final coverScale = (cardWidth / img.width) > (cardHeight / img.height)
          ? cardWidth / img.width
          : cardHeight / img.height;
      final cw = img.width * coverScale;
      final ch = img.height * coverScale;
      canvas.drawImageRect(
        img,
        Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
        Rect.fromLTWH((cardWidth - cw) / 2, (cardHeight - ch) / 2, cw, ch),
        Paint()
          ..filterQuality = FilterQuality.low
          ..imageFilter = ui.ImageFilter.blur(sigmaX: 55, sigmaY: 55),
      );
      canvas.drawRect(
        Rect.fromLTWH(0, 0, cardWidth, cardHeight),
        Paint()..color = Colors.black.withValues(alpha: 0.38),
      );
    } else {
      canvas.drawRect(
        Rect.fromLTWH(0, 0, cardWidth, cardHeight),
        Paint()..color = bgColor,
      );
    }

    // 画面本体（居中、完整、不裁切）
    canvas.drawImageRect(
      img,
      Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
      Rect.fromLTWH((cardWidth - drawW) / 2, pad, drawW, drawH),
      Paint()..filterQuality = FilterQuality.high,
    );

    // 文案（只在画面下方，永不压画面本体）
    var y = imageAreaH + gap;
    if (hasCaption) {
      captionPainter.paint(canvas, Offset(pad, y));
      y += captionPainter.height + 20;
    }

    // 页脚：左署名（用户自己的名字/签名），右日期（可隐藏）
    if (footerLeft.isNotEmpty) {
      footerPainter.paint(canvas, Offset(pad, y + 4));
    }
    if (dateStr.isNotEmpty) {
      datePainter.paint(
        canvas,
        Offset(cardWidth - pad - datePainter.width, y + 8),
      );
    }

    final picture = recorder.endRecording();
    final out = await picture.toImage(cardWidth.toInt(), cardHeight.toInt());
    final byteData = await out.toByteData(format: ui.ImageByteFormat.png);
    return byteData!.buffer.asUint8List();
  }
}
