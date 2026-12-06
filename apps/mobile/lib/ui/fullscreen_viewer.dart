import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../core/l10n.dart';

/// 全屏查看图片（支持双指缩放），替代原来的编辑页。
class FullscreenViewer extends StatelessWidget {
  const FullscreenViewer({super.key, required this.bytes, this.title});

  final Uint8List bytes;
  final String? title;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(title ?? S.tr('查看图片')),
      ),
      body: Center(
        child: InteractiveViewer(
          minScale: 0.5,
          maxScale: 6,
          child: Image.memory(bytes, fit: BoxFit.contain),
        ),
      ),
    );
  }

  static void show(BuildContext context, Uint8List bytes, {String? title}) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => FullscreenViewer(bytes: bytes, title: title),
    ));
  }
}

/// 分享本地文件：Android 走系统分享，Windows 打开资源管理器并选中文件。
Future<void> shareLocalFile(BuildContext context, String path) async {
  if (Platform.isAndroid) {
    try {
      await AdbShare.shareFile(path);
      return;
    } catch (_) {}
  }

  if (Platform.isWindows) {
    // 用资源管理器定位文件，用户可自行拖入任意聊天窗口
    await Process.start('explorer', ['/select,', path]);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(S.tr('已打开文件所在目录：{p}', {'p': path}))),
      );
    }
    return;
  }

  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(S.tr('文件位置：{p}', {'p': path}))),
    );
  }
}

/// 与原生分享通道的桥（Android 侧用 FileProvider 发 ACTION_SEND）。
class AdbShare {
  static const _channel =
      MethodChannel('io.screenbridge/adb');

  static Future<void> shareFile(String path) =>
      _channel.invokeMethod('shareFile', {'path': path});
}
