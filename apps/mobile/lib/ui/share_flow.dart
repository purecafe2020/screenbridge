import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/l10n.dart';
import '../core/share_card.dart';
import '../core/share_gallery.dart';

/// 统一分发流程：
/// 图片 → 生成竖版卡片（画面+水印+可编辑文案）→ 分享
/// 视频 → 带文案分享视频文件
/// 分享后：按设置项决定删/留本地原文件，并记入作品墙。
class ShareFlow {
  ShareFlow._();

  /// [bytes] 图片为已打水印的截图；视频为其首帧缩略图（可空）。
  /// [path] 本地原文件（截图 png 或录像 mp4/ts）。
  static void show(
    BuildContext context, {
    required String path,
    Uint8List? bytes,
    required bool isVideo,
    String source = 'ScreenBridge',
  }) {
    final captionCtrl = TextEditingController();
    bool busy = false;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => Padding(
          padding: EdgeInsets.only(
            left: 16,
            right: 16,
            top: 16,
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade600,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                isVideo ? S.tr('分享录像') : S.tr('生成分享卡片'),
                style: Theme.of(ctx).textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: captionCtrl,
                maxLines: 3,
                autofocus: false,
                decoration: InputDecoration(
                  labelText: S.tr('写一句文案（可选）'),
                  hintText: S.tr('记下这一刻…'),
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                S.tr(isVideo
                    ? '将分享视频文件与这段文字，分享后按设置处理本地文件。'
                    : '将生成一张竖版卡片（含画面与这段文字），分享后按设置处理本地文件。'),
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: busy
                    ? null
                    : () async {
                        setSheetState(() => busy = true);
                        await _run(
                          ctx,
                          path: path,
                          bytes: bytes,
                          isVideo: isVideo,
                          caption: captionCtrl.text,
                          source: source,
                        );
                        if (ctx.mounted) Navigator.pop(ctx);
                      },
                icon: busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send_outlined),
                label: Text(busy ? S.tr('处理中…') : S.tr('分享')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Future<void> _run(
    BuildContext context, {
    required String path,
    Uint8List? bytes,
    required bool isVideo,
    required String caption,
    required String source,
  }) async {
    final text = caption.trim();
    String sharePath = path;

    try {
      // 图片：生成竖版卡片，分享卡片文件
      if (!isVideo && bytes != null) {
        final cardBytes = await ShareCard.build(bytes, text);
        final dir = await Directory.systemTemp.createTemp('sb_card_');
        sharePath = '${dir.path}${Platform.pathSeparator}card.png';
        await File(sharePath).writeAsBytes(cardBytes);
      }
    } catch (_) {
      // 卡片生成失败则退回分享原文件
      sharePath = path;
    }

    // 调系统分享（带文案）
    await _share(sharePath, text);

    // 记入作品墙（用原始截图/首帧做缩略图）
    if (bytes != null) {
      await ShareGallery.add(
        thumbSource: bytes,
        source: source,
        isVideo: isVideo,
      );
    }

    // 分享后按设置处理本地原文件（默认删除）
    if (!ShareGallery.keepLocal) {
      _safeDelete(path);
    }

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ShareGallery.keepLocal
                ? S.tr('已分享，本地文件已保留')
                : S.tr('已分享，本地文件已清理'),
          ),
        ),
      );
    }
  }

  static Future<void> _share(String path, String text) async {
    if (Platform.isAndroid) {
      try {
        await const MethodChannel('io.screenbridge/adb')
            .invokeMethod('shareFile', {'path': path, 'text': text});
        return;
      } catch (_) {}
    }
    if (Platform.isWindows) {
      await Process.start('explorer', ['/select,', path]);
      if (text.isNotEmpty) await Clipboard.setData(ClipboardData(text: text));
    }
  }

  static void _safeDelete(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}
