import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/l10n.dart';
import '../core/share_card.dart';
import '../core/share_channels.dart';
import '../core/share_gallery.dart';

/// 分发流程（卖点）：
/// 文案 → 选渠道网格（中文国内优先/英文海外优先）→ 拉起目标 App 或网页版
/// → 用户回来点"已发布"→ 才归档（记作品墙 + 按设置决定删/留本地）。
///
/// 诚实边界：平台不开放直接发布接口，我们只把成品交给目标 App/网页版，
/// 最后一步由用户完成；"是否已发布"由用户确认，App 拿不到回执。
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

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => Padding(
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
              S.tr('分发到'),
              style: Theme.of(ctx).textTheme.titleMedium,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: captionCtrl,
              maxLines: 3,
              decoration: InputDecoration(
                labelText: S.tr('写一句文案（可选）'),
                hintText: S.tr('记下这一刻…'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              S.tr('下一步选择平台；发布完成后回来确认，才会清理本地文件。'),
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: () {
                final caption = captionCtrl.text.trim();
                Navigator.pop(ctx);
                _pickChannel(
                  context,
                  path: path,
                  bytes: bytes,
                  isVideo: isVideo,
                  caption: caption,
                  source: source,
                );
              },
              icon: const Icon(Icons.arrow_forward_outlined),
              label: Text(S.tr('下一步：选平台')),
            ),
          ],
        ),
      ),
    );
  }

  /// 渠道网格页。
  static void _pickChannel(
    BuildContext context, {
    required String path,
    Uint8List? bytes,
    required bool isVideo,
    required String caption,
    required String source,
  }) {
    final ordered = channelsFirst(S.lang);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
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
            Text(S.tr('分发到哪个平台？'),
                style: Theme.of(ctx).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              S.tr('点平台会把卡片交给它，最后一步在平台里完成。'),
              style: Theme.of(ctx).textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            Flexible(
              child: GridView.builder(
                shrinkWrap: true,
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 4,
                  mainAxisSpacing: 12,
                  crossAxisSpacing: 12,
                  childAspectRatio: 0.82,
                ),
                itemCount: ordered.length,
                itemBuilder: (_, i) {
                  final ch = ordered[i];
                  return _channelTile(
                    ctx,
                    ch,
                    onTap: () {
                      Navigator.pop(ctx);
                      _doShare(
                        context,
                        channel: ch,
                        path: path,
                        bytes: bytes,
                        isVideo: isVideo,
                        caption: caption,
                        source: source,
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  static Widget _channelTile(BuildContext ctx, ShareChannel ch,
      {required VoidCallback onTap}) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircleAvatar(
            radius: 26,
            backgroundColor: ch.color,
            child: Text(
              ch.initial,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            ch.name(S.lang),
            style: Theme.of(ctx).textTheme.labelSmall,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }

  static Future<void> _doShare(
    BuildContext context, {
    required ShareChannel channel,
    required String path,
    Uint8List? bytes,
    required bool isVideo,
    required String caption,
    required String source,
  }) async {
    // 生成成品（图片→竖版卡片；视频→原文件）
    String sharePath = path;
    try {
      if (!isVideo && bytes != null) {
        final cardBytes = await ShareCard.build(bytes, caption);
        final dir = await Directory.systemTemp.createTemp('sb_card_');
        sharePath = '${dir.path}${Platform.pathSeparator}card.png';
        await File(sharePath).writeAsBytes(cardBytes);
      }
    } catch (_) {
      sharePath = path;
    }

    // 拉起渠道
    await _launch(channel, sharePath, caption);

    if (!context.mounted) return;

    // 关键：不自动删。让用户回来确认，确认后才归档。
    final confirmed = await _confirmPublished(context, channel);
    if (confirmed != true || !context.mounted) return;

    if (bytes != null) {
      await ShareGallery.add(
        thumbSource: bytes,
        source: source,
        channel: channel.name(S.lang),
        isVideo: isVideo,
      );
    }
    if (!ShareGallery.keepLocal) _safeDelete(path);

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ShareGallery.keepLocal
                ? S.tr('已归档，本地文件已保留')
                : S.tr('已归档，本地文件已清理'),
          ),
        ),
      );
    }
  }

  /// 拉起渠道：Android 指定包名，PC/无 App 打开网页版 + 复制文案。
  static Future<void> _launch(
      ShareChannel ch, String path, String caption) async {
    if (Platform.isAndroid) {
      try {
        await const MethodChannel('io.screenbridge/adb').invokeMethod(
          'shareToApp',
          {'path': path, 'text': caption, 'package': ch.androidPackage},
        );
        return;
      } catch (_) {}
    }
    if (Platform.isWindows) {
      await Process.start('explorer', ['/select,', path]);
      if (caption.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: caption));
      }
      if (ch.webUrl != null) {
        await Process.start('cmd', ['/c', 'start', '', ch.webUrl!]);
      }
    }
  }

  /// 用户回到 App 后确认是否已发布。
  static Future<bool?> _confirmPublished(
      BuildContext context, ShareChannel ch) {
    return showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('发布到{ch}了吗？', {'ch': ch.name(S.lang)})),
        content: Text(S.tr(
          '请确认已在 {ch} 里发布成功。只有你确认后，才会把这条记入作品墙并按设置处理本地文件。',
          {'ch': ch.name(S.lang)},
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(S.tr('还没，保留文件')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('已发布，归档')),
          ),
        ],
      ),
    );
  }

  static void _safeDelete(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}
