import 'dart:io';

import 'package:flutter/material.dart';

import '../core/l10n.dart';
import '../core/share_gallery.dart';

/// 作品墙：只展示"分享过什么"的小索引（缩略图+时间+来源），不存原文件。
class ShareGalleryPage extends StatefulWidget {
  const ShareGalleryPage({super.key});

  @override
  State<ShareGalleryPage> createState() => _ShareGalleryPageState();
}

class _ShareGalleryPageState extends State<ShareGalleryPage> {
  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    await ShareGallery.load();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final items = ShareGallery.items;
    return Scaffold(
      appBar: AppBar(
        title: Text(S.tr('我的分享')),
        actions: [
          if (items.isNotEmpty)
            IconButton(
              tooltip: S.tr('清空'),
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: () async {
                await ShareGallery.clear();
                if (mounted) setState(() {});
              },
            ),
        ],
      ),
      body: items.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  S.tr('还没有分享记录。分享过的截图/录像会出现在这里（只留小图，不占空间）。'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
            )
          : ListView.separated(
              itemCount: items.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final e = items[i];
                final time = DateTime.fromMillisecondsSinceEpoch(e['time'] as int);
                return FutureBuilder<File?>(
                  future: ShareGallery.thumbFile(i),
                  builder: (ctx, snap) {
                    final thumb = snap.data;
                    return ListTile(
                      leading: thumb != null
                          ? Image.file(thumb, width: 56, height: 56, fit: BoxFit.cover)
                          : const Icon(Icons.image_outlined, size: 40),
                      title: Text(
                        (e['source'] as String? ?? '') +
                            (e['video'] == true ? ' · ${S.tr('录像')}' : ' · ${S.tr('截图')}'),
                      ),
                      subtitle: Text(
                        '${time.month}/${time.day} ${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}'
                        '${(e['channel'] as String? ?? '').isEmpty ? '' : '  →  ${e['channel']}'}',
                      ),
                      trailing: IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () async {
                          await ShareGallery.removeAt(i);
                          if (mounted) setState(() {});
                        },
                      ),
                    );
                  },
                );
              },
            ),
    );
  }
}
