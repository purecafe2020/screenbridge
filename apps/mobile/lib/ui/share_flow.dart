import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';

import '../core/distribution.dart';
import '../core/l10n.dart';
import '../core/profile.dart';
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
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _ShareSheet(
        parentContext: context,
        path: path,
        bytes: bytes,
        isVideo: isVideo,
        source: source,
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
    String? cardDate,
    bool forceCard = false,
  }) async {
    String sharePath = path;
    // 图片 → 竖版卡片；视频 → 原文件
    try {
      if (!isVideo && bytes != null) {
        final cardBytes = await ShareCard.build(
          bytes,
          caption,
          style: ShareCardPrefs.style,
          author: Profile.displayName,
          signature: Profile.signature,
          date: cardDate,
          forceCard: forceCard,
        );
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

  /// 一键分发（多选）：按平台备齐素材 → 发布队列逐个直达 → 一次性归档。
  static Future<void> _doQueue(
    BuildContext context, {
    required List<ShareChannel> channels,
    required String path,
    Uint8List? bytes,
    required bool isVideo,
    required String caption,
    required String source,
  }) async {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );

    var plan = <DistributionItem>[];
    final files = <String, String>{};
    double? srcAspect;
    try {
      if (!isVideo && bytes != null) {
        plan = await planImageDistribution(
            png: bytes, caption: caption, channels: channels);
        final dir = await Directory.systemTemp.createTemp('sb_dist_');
        final ts = DateTime.now().millisecondsSinceEpoch;
        for (final item in plan) {
          final v = item.variantPng;
          if (v != null) {
            final p =
                '${dir.path}${Platform.pathSeparator}dist_${item.channel.id}_$ts.png';
            await File(p).writeAsBytes(v);
            files[item.channel.id] = p;
            await _saveToAlbum(p, false);
          } else {
            files[item.channel.id] = path;
          }
        }
        await _saveToAlbum(path, false);
        srcAspect = await imageAspectOf(bytes);
      } else {
        plan = planVideoDistribution(caption: caption, channels: channels);
        for (final item in plan) {
          files[item.channel.id] = path;
        }
        await _saveToAlbum(path, true);
        if (bytes != null) srcAspect = await imageAspectOf(bytes);
      }
    } catch (_) {
      // 备齐失败不阻断：退回「原文案 + 原文件」队列，用户仍可逐个发布
      plan = planVideoDistribution(caption: caption, channels: channels);
      for (final item in plan) {
        files[item.channel.id] = path;
      }
    }

    if (!context.mounted) return;
    Navigator.pop(context); // 关掉备齐中的对话框

    final queue = PublishQueue(plan);
    final published = await showModalBottomSheet<List<ShareChannel>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _QueueSheet(
        queue: queue,
        files: files,
        isVideo: isVideo,
        sourceAspect: srcAspect,
      ),
    );

    if (!context.mounted) return;
    if (published == null || published.isEmpty) {
      if (published != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(S.tr('全部跳过，未归档'))),
        );
      }
      return;
    }

    // 队列结束才归档一次：作品墙一条记录写全部已发布平台
    final names = published.map((c) => c.name(S.lang)).join('、');
    if (bytes != null) {
      await ShareGallery.add(
        thumbSource: bytes,
        source: source,
        channel: names,
        isVideo: isVideo,
      );
    }
    if (!ShareGallery.keepLocal) _safeDelete(path);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(S.tr('已归档：{chs}', {'chs': names}))),
      );
    }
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

/// 分发第一步（可多选）：写文案 + 勾选平台。
/// 选 1 个 = 走原单平台流程；选多个 = 一键备齐 + 发布队列。
class _ShareSheet extends StatefulWidget {
  const _ShareSheet({
    required this.parentContext,
    required this.path,
    required this.bytes,
    required this.isVideo,
    required this.source,
  });

  final BuildContext parentContext;
  final String path;
  final Uint8List? bytes;
  final bool isVideo;
  final String source;

  @override
  State<_ShareSheet> createState() => _ShareSheetState();
}

class _ShareSheetState extends State<_ShareSheet> {
  final _captionCtrl = TextEditingController();
  final _ordered = channelsFirst(S.lang);
  final _selected = <String>{};
  ShareCardStyle _cardStyle = ShareCardPrefs.style;

  // 分享卡日期：0 今天 / 1 昨天 / 2 自定义 / 3 不显示。
  // 日期是「这次分发」的内容决定，不持久化（存下来明天就过期了）；
  // 默认今天且没动过时，沿用旧规则（没文案没署名 → 原图直出）；
  // 一旦明确选过日期，这本身就是一种输入，会生成带该日期的卡片。
  int _dateMode = 0;
  DateTime? _customDate;
  bool _dateTouched = false;

  static String _fmtDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  String get _cardDate {
    final now = DateTime.now();
    return switch (_dateMode) {
      1 => _fmtDate(now.subtract(const Duration(days: 1))),
      2 => _fmtDate(_customDate ?? now),
      3 => '',
      _ => _fmtDate(now),
    };
  }

  Future<void> _pickCardDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _customDate ?? DateTime.now(),
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _dateMode = 2;
      _customDate = picked;
      _dateTouched = true;
    });
  }

  @override
  void dispose() {
    _captionCtrl.dispose();
    super.dispose();
  }

  void _confirm() {
    final chosen = [
      for (final ch in _ordered)
        if (_selected.contains(ch.id)) ch,
    ];
    if (chosen.isEmpty) return;
    final caption = _captionCtrl.text.trim();
    Navigator.pop(context);
    if (chosen.length == 1) {
      ShareFlow._doShare(
        widget.parentContext,
        channel: chosen.first,
        path: widget.path,
        bytes: widget.bytes,
        isVideo: widget.isVideo,
        caption: caption,
        source: widget.source,
        cardDate: _cardDate,
        forceCard: _dateTouched && _dateMode != 3,
      );
    } else {
      ShareFlow._doQueue(
        widget.parentContext,
        channels: chosen,
        path: widget.path,
        bytes: widget.bytes,
        isVideo: widget.isVideo,
        caption: caption,
        source: widget.source,
      );
    }
  }

  @override
  Widget build(BuildContext ctx) {
    final n = _selected.length;
    return Padding(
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
            controller: _captionCtrl,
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
            S.tr('可多选平台一次备齐：文案会按各平台习惯自动适配，图片按推荐比例生成变体。'),
            style: Theme.of(ctx).textTheme.bodySmall,
          ),
          if (!widget.isVideo && widget.bytes != null) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Text(S.tr('卡片模板'),
                    style: Theme.of(ctx).textTheme.bodyMedium),
                const SizedBox(width: 10),
                for (final s in ShareCardStyle.values) ...[
                  ChoiceChip(
                    label: Text(s == ShareCardStyle.light
                        ? S.tr('极简白')
                        : (s == ShareCardStyle.blur
                            ? S.tr('幻影')
                            : S.tr('经典黑'))),
                    selected: _cardStyle == s,
                    onSelected: (_) async {
                      setState(() => _cardStyle = s);
                      await ShareCardPrefs.save(s);
                    },
                  ),
                  const SizedBox(width: 8),
                ],
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Text(S.tr('卡片日期'),
                    style: Theme.of(ctx).textTheme.bodyMedium),
                ChoiceChip(
                  label: Text(S.tr('今天')),
                  selected: _dateMode == 0,
                  onSelected: (_) => setState(() {
                    _dateMode = 0;
                    _dateTouched = true;
                  }),
                ),
                ChoiceChip(
                  label: Text(S.tr('昨天')),
                  selected: _dateMode == 1,
                  onSelected: (_) => setState(() {
                    _dateMode = 1;
                    _dateTouched = true;
                  }),
                ),
                ChoiceChip(
                  label: Text(_dateMode == 2 && _customDate != null
                      ? _fmtDate(_customDate!)
                      : S.tr('选日期')),
                  selected: _dateMode == 2,
                  onSelected: (_) => _pickCardDate(),
                ),
                ChoiceChip(
                  label: Text(S.tr('不显示')),
                  selected: _dateMode == 3,
                  onSelected: (_) => setState(() {
                    _dateMode = 3;
                    _dateTouched = true;
                  }),
                ),
              ],
            ),
          ],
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
              itemCount: _ordered.length,
              itemBuilder: (_, i) {
                final ch = _ordered[i];
                final picked = _selected.contains(ch.id);
                return InkWell(
                  onTap: () => setState(() {
                    if (picked) {
                      _selected.remove(ch.id);
                    } else {
                      _selected.add(ch.id);
                    }
                  }),
                  borderRadius: BorderRadius.circular(12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          CircleAvatar(
                            radius: 26,
                            backgroundColor:
                                picked ? ch.color : ch.color.withValues(alpha: 0.45),
                            child: Text(
                              ch.initial,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          if (picked)
                            Positioned(
                              right: -2,
                              top: -2,
                              child: Container(
                                decoration: const BoxDecoration(
                                  color: Colors.green,
                                  shape: BoxShape.circle,
                                ),
                                padding: const EdgeInsets.all(2),
                                child: const Icon(Icons.check,
                                    size: 12, color: Colors.white),
                              ),
                            ),
                        ],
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
              },
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Text(
                  n == 0
                      ? S.tr('先选要分发的平台')
                      : S.tr('已选 {n} 个平台', {'n': '$n'}),
                  style: Theme.of(ctx).textTheme.bodyMedium,
                ),
              ),
              FilledButton(
                onPressed: n == 0 ? null : _confirm,
                child: Text(
                  n <= 1
                      ? S.tr('下一步')
                      : S.tr('一键备齐 {n} 个平台', {'n': '$n'}),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 发布队列页：逐个平台「打开 → 回来点已发布/跳过」，结束时把
/// 实际发布了的平台列表交回 ShareFlow 一次性归档。
class _QueueSheet extends StatefulWidget {
  const _QueueSheet({
    required this.queue,
    required this.files,
    required this.isVideo,
    required this.sourceAspect,
  });

  final PublishQueue queue;
  final Map<String, String> files;
  final bool isVideo;
  final double? sourceAspect;

  @override
  State<_QueueSheet> createState() => _QueueSheetState();
}

class _QueueSheetState extends State<_QueueSheet> {
  PublishQueue get _q => widget.queue;

  Future<void> _openCurrent() async {
    final item = _q.currentItem;
    if (item == null) return;
    final caption =
        item.caption.isNotEmpty ? item.caption : S.tr('记下这一刻…');
    await ShareFlow._copyText(caption);
    final ok = await ShareFlow._launch(
      item.channel,
      widget.files[item.channel.id] ?? '',
      caption,
    );
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(S.tr(
          '未能直接打开 {ch}，可改从相册选图/视频、粘贴文案手动发布。',
          {'ch': item.channel.name(S.lang)},
        )),
      ));
    }
  }

  @override
  Widget build(BuildContext ctx) {
    final total = _q.items.length;
    final finished = _q.isFinished;
    return Padding(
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
              Text(S.tr('发布队列'),
                  style: Theme.of(ctx).textTheme.titleMedium),
              const Spacer(),
              Text(
                finished
                    ? S.tr('已完成')
                    : S.tr('第 {a}/{b} 个',
                        {'a': '${_q.current + 1}', 'b': '$total'}),
                style: Theme.of(ctx).textTheme.bodyMedium,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: total,
              itemBuilder: (_, i) {
                final item = _q.items[i];
                final st = _q.statusAt(i);
                final isCurrent = !finished && i == _q.current;
                final warn = widget.isVideo &&
                    widget.sourceAspect != null &&
                    aspectMismatch(
                        widget.sourceAspect!, item.channel.videoAspect);
                return ListTile(
                  dense: true,
                  leading: CircleAvatar(
                    radius: 16,
                    backgroundColor: item.channel.color,
                    child: Text(
                      item.channel.initial,
                      style:
                          const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                  title: Text(item.channel.name(S.lang)),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (item.caption.isNotEmpty)
                        Text(item.caption,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                      if (warn)
                        Text(
                          S.tr('平台推荐比例与素材不一致，未做适配（改比例需重编码）'),
                          style: TextStyle(
                              color: Colors.amber.shade700, fontSize: 12),
                        ),
                    ],
                  ),
                  trailing: Text(
                    switch (st) {
                      QueueStatus.published => S.tr('已发布'),
                      QueueStatus.skipped => S.tr('已跳过'),
                      QueueStatus.pending =>
                        isCurrent ? S.tr('当前') : S.tr('待发布'),
                    },
                    style: TextStyle(
                      color: st == QueueStatus.published
                          ? Colors.green
                          : (isCurrent ? Colors.amber.shade700 : null),
                      fontWeight:
                          isCurrent ? FontWeight.bold : FontWeight.normal,
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 12),
          if (!finished) ...[
            FilledButton.icon(
              onPressed: _openCurrent,
              icon: const Icon(Icons.open_in_new),
              label: Text(S.tr('打开 {ch}',
                  {'ch': _q.currentItem!.channel.name(S.lang)})),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => setState(_q.markSkipped),
                    child: Text(S.tr('跳过')),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: () => setState(_q.markPublished),
                    child: Text(S.tr('已发布，下一个')),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            TextButton(
              onPressed: () => Navigator.pop(ctx, _q.publishedChannels),
              child: Text(S.tr('结束队列')),
            ),
          ] else ...[
            Text(
              S.tr('已发布 {a} 个 · 跳过 {b} 个', {
                'a': '${_q.publishedCount}',
                'b': '${total - _q.publishedCount}',
              }),
              textAlign: TextAlign.center,
              style: Theme.of(ctx).textTheme.bodyMedium,
            ),
            const SizedBox(height: 10),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, _q.publishedChannels),
              child: Text(S.tr('完成')),
            ),
          ],
        ],
      ),
    );
  }
}
