import 'package:flutter/material.dart';

import '../core/l10n.dart';

/// 磁力任务（占位页）：功能尚未上线，如实说明规划与前置条件，
/// 不放任何假装可用的按钮/输入框。返回走 AppBar 默认返回键。
class MagnetPage extends StatelessWidget {
  const MagnetPage({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          S.tr('磁力任务'),
          style: theme.textTheme.titleMedium
              ?.copyWith(fontSize: 17, fontWeight: FontWeight.w600),
        ),
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.hub_outlined, size: 48, color: cs.onSurfaceVariant),
              const SizedBox(height: 20),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    S.tr('磁力任务'),
                    style: theme.textTheme.titleMedium
                        ?.copyWith(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: cs.inverseSurface,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      'Pro',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: cs.onInverseSurface,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                S.tr('即将推出：磁力链接下载到自建服务器，边下边播、进播单推流'),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(fontSize: 13, height: 1.6),
              ),
              const SizedBox(height: 12),
              Text(
                S.tr('需要自建服务器 + qBittorrent，下载与文件都只在你自己的服务器上。'),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 12,
                  height: 1.6,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
