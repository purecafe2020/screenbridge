import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/l10n.dart';
import '../core/rtmp_push_guide.dart';

/// 「如何获取推流地址」辅助：各平台开播后台获取步骤 + 粘贴拆分。
/// 入口在推流页服务器/推流码输入框旁；整段复制回来可自动拆成
/// 服务器地址与推流码两栏。只引导用户取自己账号的推流地址，
/// 推流码界面脱敏、不落盘。
Future<void> showRtmpPushGuide(
  BuildContext context, {
  required void Function(String server, String key) onUse,
  String? initialEntryId,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) =>
        _RtmpPushGuideDialog(onUse: onUse, initialEntryId: initialEntryId),
  );
}

class _RtmpPushGuideDialog extends StatefulWidget {
  const _RtmpPushGuideDialog({required this.onUse, this.initialEntryId});

  final void Function(String server, String key) onUse;

  /// OBS 面板选的平台：打开即展开该条目。
  final String? initialEntryId;

  @override
  State<_RtmpPushGuideDialog> createState() => _RtmpPushGuideDialogState();
}

class _RtmpPushGuideDialogState extends State<_RtmpPushGuideDialog> {
  RtmpPasteResult? _detect;
  bool _clipboardEmpty = false;

  Future<void> _pasteAndDetect() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (!mounted) return;
    setState(() {
      _clipboardEmpty = text.isEmpty;
      _detect = text.isEmpty ? null : detectRtmpPaste(text);
    });
  }

  void _use(RtmpPasteResult d) {
    Navigator.of(context).pop();
    widget.onUse(d.server, d.key);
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

  Widget _detectBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_clipboardEmpty) {
      return _banner(context, Icons.content_paste_off_outlined,
          S.tr('剪贴板是空的，先去直播间后台复制推流地址再回来。'), scheme.error);
    }
    final d = _detect;
    if (d == null) return const SizedBox.shrink();
    final platform =
        d.entry == null ? '' : '${S.tr(d.entry!.name)} · ';
    switch (d.kind) {
      case RtmpPasteKind.full:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _banner(
                context,
                Icons.podcasts_outlined,
                S.tr('已拆出服务器地址和推流码：{masked}',
                    {'masked': '$platform${d.masked}'}),
                scheme.primary),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: () => _use(d),
              icon: const Icon(Icons.check, size: 18),
              label: Text(S.tr('填入服务器与推流码')),
            ),
          ],
        );
      case RtmpPasteKind.serverOnly:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _banner(
                context,
                Icons.info_outline,
                S.tr('这是服务器地址，还缺推流码。回开播后台把推流码（串流密钥）也复制过来。'),
                scheme.tertiary),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: () => _use(d),
              child: Text(S.tr('先填入服务器地址')),
            ),
          ],
        );
      case RtmpPasteKind.keyOnly:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _banner(
                context,
                Icons.info_outline,
                S.tr('这像是一串推流码，还缺服务器地址。回开播后台把服务器地址也复制过来。'),
                scheme.tertiary),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: () => _use(d),
              child: Text(S.tr('先填入推流码')),
            ),
          ],
        );
      case RtmpPasteKind.unknown:
        return _banner(
            context,
            Icons.help_outline,
            S.tr('没认出推流地址。推流地址形如 rtmp://服务器/应用名，推流码在自己直播间后台的开播设置里。'),
            scheme.tertiary);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(S.tr('如何获取推流地址')),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                S.tr('推流地址在你自己直播间后台的「开播设置」里：服务器地址填第一栏，推流码（串流密钥）填第二栏。整段复制回来粘贴检测，会自动拆开。'),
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
              for (final e in rtmpPushGuideEntries)
                ExpansionTile(
                  key: ValueKey(e.id),
                  initiallyExpanded: e.id == widget.initialEntryId,
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 8),
                  title: Text(S.tr(e.name)),
                  subtitle: Text(
                    S.tr(e.example),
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
                S.tr('只用你自己账号的推流地址推流；推流码等同密码，不要分享给任何人，泄露后立即回后台重置。'),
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
