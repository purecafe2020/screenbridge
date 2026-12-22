import 'package:flutter/material.dart';

import '../core/l10n.dart';
import '../core/regional_presets.dart';

/// 地区预设面板：港台新闻直播群 + 日韩平台入口。
/// 点选把官方入口填回地址栏并立即解析（与直播间指南
/// 同一回调形态）；入口只占地址栏一个图标，不占主 UI。
Future<void> showRegionalPresets(
  BuildContext context, {
  required void Function(String url) onUseUrl,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (ctx) {
      final groups = regionalPresetsByRegion();
      return SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          children: [
            Text(S.tr('地区预设'),
                style: Theme.of(ctx).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              S.tr('官方公开入口，点选即解析。标注「需地区网络」的请先切到对应地区网络（自备，本工具不绕地区限制）；付费/DRM 内容不解析。'),
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
            for (final entry in groups.entries) ...[
              const SizedBox(height: 14),
              Text(S.tr(entry.key),
                  style: Theme.of(ctx).textTheme.labelLarge),
              for (final p in entry.value)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.public_outlined, size: 20),
                  title: Text(S.tr(p.name)),
                  subtitle: Text(
                      '${S.tr(p.note)}${p.needsRegionNetwork ? ' · ${S.tr('需地区网络')}' : ''}'),
                  trailing: const Icon(Icons.chevron_right, size: 18),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    onUseUrl(p.url);
                  },
                ),
            ],
          ],
        ),
      );
    },
  );
}
