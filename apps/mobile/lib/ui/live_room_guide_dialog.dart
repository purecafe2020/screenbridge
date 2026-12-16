import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/l10n.dart';
import '../core/live_room_guide.dart';

/// 「如何获取直播间地址」辅助：各平台复制步骤 + 粘贴检测。
/// 入口在地址栏旁；检测到直播间地址可一键填入并解析，
/// 免得用户对着分享文案猜该贴哪一段。
Future<void> showLiveRoomGuide(
  BuildContext context, {
  required void Function(String url) onUseUrl,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _LiveRoomGuideDialog(onUseUrl: onUseUrl),
  );
}

class _LiveRoomGuideDialog extends StatefulWidget {
  const _LiveRoomGuideDialog({required this.onUseUrl});

  final void Function(String url) onUseUrl;

  @override
  State<_LiveRoomGuideDialog> createState() => _LiveRoomGuideDialogState();
}

class _LiveRoomGuideDialogState extends State<_LiveRoomGuideDialog> {
  LiveRoomDetectResult? _detect;
  bool _clipboardEmpty = false;

  Future<void> _pasteAndDetect() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (!mounted) return;
    setState(() {
      _clipboardEmpty = text.isEmpty;
      _detect = text.isEmpty ? null : detectLiveRoomPaste(text);
    });
  }

  void _use(String url) {
    Navigator.of(context).pop();
    widget.onUseUrl(url);
  }

  Widget _detectBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_clipboardEmpty) {
      return _banner(context, Icons.content_paste_off_outlined,
          S.tr('剪贴板是空的，先去直播间复制链接再回来。'), scheme.error);
    }
    final d = _detect;
    if (d == null) return const SizedBox.shrink();
    switch (d.kind) {
      case LiveRoomDetectKind.liveRoom:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _banner(
                context,
                Icons.live_tv_outlined,
                S.tr('这是{platform}直播间地址，可以直接解析播放。',
                    {'platform': S.tr(d.entry!.name)}),
                scheme.primary),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: () => _use(d.url),
              icon: const Icon(Icons.play_arrow, size: 18),
              label: Text(S.tr('填入地址栏并解析')),
            ),
          ],
        );
      case LiveRoomDetectKind.platformOther:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _banner(
                context,
                Icons.info_outline,
                S.tr('这是{platform}的链接，但不像直播间地址（可能是点播、主页或短链）。按下面步骤重新复制，或直接试着解析。',
                    {'platform': S.tr(d.entry!.name)}),
                scheme.tertiary),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: () => _use(d.url),
              child: Text(S.tr('仍填入并解析')),
            ),
          ],
        );
      case LiveRoomDetectKind.unknown:
        return _banner(
            context,
            Icons.help_outline,
            S.tr('没认出这是哪个平台的直播间。直链和播单地址不用看本页，直接粘贴到地址栏解析即可。'),
            scheme.tertiary);
    }
  }

  Widget _banner(
      BuildContext context, IconData icon, String text, Color color) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text, style: Theme.of(context).textTheme.bodySmall),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(S.tr('如何获取直播间地址')),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                S.tr('在直播间里点「分享 → 复制链接」，回来粘贴即可；整段分享文案也能直接贴，会自动截出网址。'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: _pasteAndDetect,
                icon: const Icon(Icons.content_paste_outlined, size: 18),
                label: Text(S.tr('粘贴剪贴板并检测')),
              ),
              const SizedBox(height: 10),
              _detectBanner(context),
              const SizedBox(height: 6),
              for (final e in liveRoomGuideEntries)
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 8),
                  title: Text(S.tr(e.name)),
                  subtitle: Text(
                    e.example,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                  ),
                  children: [
                    for (var i = 0; i < e.steps.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${i + 1}. ',
                                style: Theme.of(context).textTheme.bodySmall),
                            Expanded(
                              child: Text(S.tr(e.steps[i]),
                                  style:
                                      Theme.of(context).textTheme.bodySmall),
                            ),
                          ],
                        ),
                      ),
                    if (e.note != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          S.tr(e.note!),
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                  ],
                ),
              const SizedBox(height: 8),
              Text(
                S.tr('只解析播放你有权观看的内容；转推直播请用自己的推流地址，并确认有权分发。'),
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(S.tr('关闭')),
        ),
      ],
    );
  }
}
