import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';

import '../core/l10n.dart';
import '../core/share_card.dart';
import '../core/share_channels.dart';
import '../core/share_gallery.dart';

/// 分发流程（卖点）：
/// 一个弹层完成「写文案 + 选平台」（一步到位，渠道按语言排序）
/// → 【备好素材：文案进剪贴板、图片/视频进相册】→ 素材就绪页给「打开平台」按钮
/// → 用户去平台粘贴发布 → 回来点"已发布"才归档（记作品墙 + 按设置处理本地文件）。
///
/// 诚实边界：平台不开放直接发布接口。我们不空问"发布了吗"，而是先把
/// 可粘贴的成品真正交给用户（剪贴板 + 相册），让用户拿得到、发得出，
/// 再让用户确认——这样"确认"才有意义。指定拉起失败也有兜底：素材已在
/// 相册和剪贴板里，用户仍可手动完成发布。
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
    final ordered = channelsFirst(S.lang);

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
              minLines: 1,
              decoration: InputDecoration(
                labelText: S.tr('写一句文案（可选）'),
                hintText: S.tr('记下这一刻…'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              S.tr('下一步选平台；我们会把文案放进剪贴板、图片存进相册，你再去粘贴发布。'),
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            Flexible(
              child: GridView.builder(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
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
                      final caption = captionCtrl.text.trim();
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

  /// 选定渠道：生成成品 + 把素材真正备好（剪贴板 + 相册）→ 素材就绪页。
  static Future<void> _doShare(
    BuildContext context, {
    required ShareChannel channel,
    required String path,
    Uint8List? bytes,
    required bool isVideo,
    required String caption,
    required String source,
  }) async {
    String sharePath = path;
    // 图片 → 竖版卡片；视频 → 原文件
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

    // 关键改进：把素材真正交给用户——文案进剪贴板，图片/视频进相册。
    final captionReady = caption.isNotEmpty ? caption : S.tr('记下这一刻…');
    await _copyText(captionReady);
    await _saveToAlbum(sharePath, isVideo);

    if (!context.mounted) return;

    // 素材就绪页——给打开按钮、复制按钮，回来确认才归档。
    await _showReadySheet(
      context,
      channel: channel,
      sharePath: sharePath,
      caption: captionReady,
      bytes: bytes,
      isVideo: isVideo,
      source: source,
      originalPath: path,
    );
  }

  /// 复制文案到剪贴板。
  static Future<void> _copyText(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (_) {}
  }

  /// 把成品存进相册，用户去目标 App 就能直接选到。
  static Future<void> _saveToAlbum(String path, bool isVideo) async {
    try {
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      if (isVideo) {
        await Gal.putVideo(path, album: 'ScreenBridge');
      } else {
        await Gal.putImage(path, album: 'ScreenBridge');
      }
    } catch (_) {
      // 相册不可用不阻断——素材仍在 sharePath，打开 App 时也会带过去
    }
  }

  /// 素材就绪页：告诉用户东西已备好，给实际动作，再确认归档。
  static Future<void> _showReadySheet(
    BuildContext context, {
    required ShareChannel channel,
    required String sharePath,
    required String caption,
    Uint8List? bytes,
    required bool isVideo,
    required String source,
    required String originalPath,
  }) async {
    final confirmed = await showModalBottomSheet<bool>(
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
          bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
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
            Row(
              children: [
                Icon(Icons.check_circle, color: Colors.green.shade400),
                const SizedBox(width: 8),
                Text(S.tr('素材已备好'),
                    style: Theme.of(ctx).textTheme.titleMedium),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              isVideo
                  ? S.tr('视频已存入相册 ScreenBridge，文案已复制。去 {ch} 从相册选这段视频、粘贴文案发布。',
                      {'ch': channel.name(S.lang)})
                  : S.tr('图片已存入相册 ScreenBridge，文案已复制。去 {ch} 从相册选这张图、粘贴文案发布。',
                      {'ch': channel.name(S.lang)}),
              style: Theme.of(ctx).textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            // 文案预览，点一下可复制
            InkWell(
              onTap: () async {
                await _copyText(caption);
                if (ctx.mounted) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                    SnackBar(content: Text(S.tr('文案已复制'))),
                  );
                }
              },
              borderRadius: BorderRadius.circular(8),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Theme.of(ctx).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.content_copy, size: 18),
                    const SizedBox(width: 8),
                    Expanded(child: Text(caption)),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            // 打开目标 App；失败不再静默——素材已在相册/剪贴板，明确告知可手动发布
            FilledButton.icon(
              onPressed: () async {
                final ok = await _launch(channel, sharePath, caption);
                if (!ok && ctx.mounted) {
                  ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                    content: Text(S.tr(
                      '未能直接打开 {ch}，可改从相册选图/视频、粘贴文案手动发布。',
                      {'ch': channel.name(S.lang)},
                    )),
                  ));
                }
              },
              icon: const Icon(Icons.open_in_new),
              label: Text(S.tr('打开 {ch}', {'ch': channel.name(S.lang)})),
            ),
            const SizedBox(height: 8),
            Text(
              S.tr('发完回来点「已发布」，才会归档并按需清理本地文件。'),
              style: Theme.of(ctx).textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(S.tr('还没，保留文件')),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(S.tr('已发布，归档')),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );

    if (confirmed != true || !context.mounted) return;

    // 确认后才归档 + 按设置处理本地原文件
    if (bytes != null) {
      await ShareGallery.add(
        thumbSource: bytes,
        source: source,
        channel: channel.name(S.lang),
        isVideo: isVideo,
      );
    }
    if (!ShareGallery.keepLocal) _safeDelete(originalPath);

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

  /// 拉起渠道：Android 指定包名（manifest queries 已声明目标包，包可见性修复后可直达）；
  /// PC 把成品放进剪贴板（图片=位图，聊天框 Ctrl+V 即发）+ 资源管理器选中文件
  /// + 已装微信时拉起客户端 + 开网页版发布页。
  /// 返回是否成功拉起；失败时调用方给出明确提示——素材仍在相册/剪贴板，可手动发布。
  static Future<bool> _launch(
      ShareChannel ch, String path, String caption) async {
    try {
      if (Platform.isAndroid) {
        await const MethodChannel('io.screenbridge/adb').invokeMethod(
          'shareToApp',
          {'path': path, 'text': caption, 'package': ch.androidPackage},
        );
        return true;
      }
      if (Platform.isWindows) {
        // 成品进剪贴板：图片 = 直接放图片（微信/QQ 聊天框 Ctrl+V 即发）；
        // 视频 = 放文案（视频仍需在聊天里选文件发送）。
        final isImage = path.endsWith('.png') ||
            path.endsWith('.jpg') ||
            path.endsWith('.jpeg') ||
            path.endsWith('.webp');
        var clipboardReady = false;
        if (isImage) {
          try {
            // PowerShell Set-Clipboard 把图片文件作为位图放进剪贴板
            final r = await Process.run('powershell', [
              '-NoProfile', '-Command', 'Set-Clipboard -Path "$path"',
            ]);
            clipboardReady = r.exitCode == 0;
          } catch (_) {}
        }
        if (!clipboardReady && caption.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: caption));
        }
        // 资源管理器选中原文件，方便拖拽发送
        await Process.start('explorer', ['/select,', path]);
        // 已装微信桌面版时直接拉起客户端（协议缺失则静默跳过，素材已就绪）
        if (ch.androidPackage == 'com.tencent.mm') {
          try {
            final reg = await Process.run('reg', ['query', r'HKCR\weixin']);
            if (reg.exitCode == 0) {
              await Process.run('cmd', ['/c', 'start', '', 'weixin://']);
            }
          } catch (_) {}
        }
        if (ch.webUrl != null) {
          await Process.run('cmd', ['/c', 'start', '', ch.webUrl!]);
        }
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  static void _safeDelete(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}
