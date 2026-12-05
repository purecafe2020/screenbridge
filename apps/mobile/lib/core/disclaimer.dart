import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'dart:ui' as ui;

/// 首次启动的免责声明：只显示一次，结果存在应用私有目录。
class Disclaimer {
  static Future<bool> shouldShow() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      return !File('${dir.path}${Platform.pathSeparator}.sb_disclaimer_accepted')
          .existsSync();
    } catch (_) {
      return true;
    }
  }

  static Future<void> accept() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      await File(
        '${dir.path}${Platform.pathSeparator}.sb_disclaimer_accepted',
      ).writeAsString('accepted');
    } catch (_) {}
  }

  static void show(BuildContext context, {required VoidCallback onAccepted}) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('使用声明'),
        content: const SingleChildScrollView(
          child: Text(
            '本工具仅供个人学习研究使用。\n\n'
            '· 仅用于你拥有版权或已获得授权的内容；\n'
            '· 请遵守当地法律法规与平台服务条款；\n'
            '· 不得用于侵犯他人隐私、盗录或传播受保护内容；\n'
            '· 受 DRM / HDCP 保护的内容系统层面无法截取，本工具不会也不能绕过；\n'
            '· 使用 ADB 调试会赋予本机较高权限，用完请关闭电视的无线调试。\n\n'
            '点击「我已了解并同意」表示你已阅读并接受以上约定。',
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () {
              accept();
              Navigator.pop(ctx);
              onAccepted();
            },
            child: const Text('我已了解并同意'),
          ),
        ],
      ),
    );
  }
}

/// 给截图打上极浅的默认水印，替代原来的手动加水印页面。
Future<Uint8List> applyLightWatermark(Uint8List source, {String text = 'ScreenBridge'}) async {
  final codec = await ui.instantiateImageCodec(source);
  final frame = await codec.getNextFrame();
  final image = frame.image;

  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawImage(image, ui.Offset.zero, ui.Paint());

  final fontSize = (image.width * 0.022).clamp(14.0, 40.0);
  final painter = TextPainter(
    text: TextSpan(
      text: text,
      style: TextStyle(
        color: const Color(0x8AFFFFFF),
        fontSize: fontSize,
        fontWeight: FontWeight.w600,
        shadows: const [
          Shadow(offset: Offset(1, 1), blurRadius: 2, color: Color(0x99000000)),
        ],
      ),
    ),
    textDirection: TextDirection.ltr,
  );
  painter.layout();

  final padding = fontSize * 0.8;
  painter.paint(
    canvas,
    ui.Offset(
      image.width - painter.width - padding,
      image.height - painter.height - padding,
    ),
  );

  final picture = recorder.endRecording();
  final output = await picture.toImage(image.width, image.height);
  final byteData =
      await output.toByteData(format: ui.ImageByteFormat.png);

  image.dispose();
  output.dispose();
  codec.dispose();

  return byteData!.buffer.asUint8List();
}
