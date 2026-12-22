import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/l10n.dart';
import '../core/platform_login.dart';
import '../core/regional_presets.dart';
import 'platform_login_page.dart';

/// 地区预设面板：港台新闻直播群 + 日韩/新马泰平台入口
/// + 公共台与付费电视抓屏指南（第3批）。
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
      return StatefulBuilder(builder: (ctx, setSheetState) {
        return SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          children: [
            Text(S.tr('地区预设'),
                style: Theme.of(ctx).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              S.tr('新闻直播点选即解析；平台入口点选看引导，去官网挑节目后复制站内链接贴回解析。标注「需地区网络」的请先切到对应地区网络（自备，本工具不绕地区限制）；付费/DRM 内容不解析。'),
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
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (p.loginPlatformId != null)
                        _LoginButton(
                          platformId: p.loginPlatformId!,
                          onChanged: () => setSheetState(() {}),
                        ),
                      Icon(
                          p.captureGuide
                              ? Icons.tv_outlined
                              : p.homepageGuide
                                  ? Icons.open_in_new_outlined
                                  : Icons.chevron_right,
                          size: 18),
                    ],
                  ),
                  onTap: () {
                    if (p.captureGuide) {
                      _showCaptureGuide(ctx, p);
                      return;
                    }
                    if (p.homepageGuide) {
                      // 首页送去解析必然失败：改引导去官网挑
                      // 节目、复制站内链接贴回（审核 2026-12-22）。
                      _showHomepageGuide(ctx, p);
                      return;
                    }
                    Navigator.of(ctx).pop();
                    onUseUrl(p.url);
                  },
                ),
            ],
          ],
        ),
        );
      });
    },
  );
}

/// 平台首页引导：官网挑节目 → 复制站内节目/直播链接 →
/// 贴回地址栏解析。需要登录的先点右侧登录图标用自己
/// 账号登录一次；付费/DRM/地区限制不绕。
void _showHomepageGuide(BuildContext context, RegionalPreset p) {
  showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(S.tr(p.name)),
      content: Text(S.tr(
        '{n}\n\n做法：打开官网挑好节目或直播，复制站内链接，贴回本工具地址栏即可解析播放。'
        '需要登录的内容，先在地区预设里点该平台右侧的登录图标，用自己的账号登录一次。'
        '付费/会员/DRM 内容不解析，地区限制请切对应地区网络（自备）。',
        {'n': S.tr(p.note)},
      )),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: Text(S.tr('知道了')),
        ),
        FilledButton(
          onPressed: () async {
            Navigator.of(ctx).pop();
            await launchUrl(Uri.parse(p.url),
                mode: LaunchMode.externalApplication);
          },
          child: Text(S.tr('打开官网')),
        ),
      ],
    ),
  );
}

/// 抓屏指南（第3批）：官方流限地区/无解析路线时，
/// 不假装能解析——说明自己账号在电视/盒子合法播放后
/// 零安装抓大屏的路径；DRM/HDCP 黑屏如实不支持。
void _showCaptureGuide(BuildContext context, RegionalPreset p) {
  showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(S.tr(p.name)),
      content: Text(S.tr(
        '这个平台官方流限对应地区、没有公开解析路线，本工具不绕地区限制和 DRM。\n\n'
        '做法：先切到对应地区网络（自备），在自己的电视/盒子上用官方 App 或浏览器打开 {u} 正常播放；'
        '然后回首页「抓大屏」连上电视（电视端零安装），即可截图、录屏或交付 OBS 推流。\n\n'
        '若画面受 DRM/HDCP 保护会出现黑屏，这是保护机制，本工具不绕过。',
        {'u': p.url},
      )),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: Text(S.tr('知道了')),
        ),
      ],
    ),
  );
}


/// 平台登录按钮（面板内）：未登录=人像图标，点开官方页
/// 登录自己账号；已登录=对勾，长按可重新登录/清除标记
/// （清除标记不删 WebView 会话，退出账号需在官方页内）。
class _LoginButton extends StatelessWidget {
  const _LoginButton({required this.platformId, required this.onChanged});

  final String platformId;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final spec = platformLoginSpecFor(platformId);
    if (spec == null) return const SizedBox.shrink();
    return FutureBuilder<bool>(
      future: PlatformLoginState.isLoggedIn(platformId),
      builder: (ctx, snap) {
        final loggedIn = snap.data ?? false;
        return IconButton(
          tooltip: loggedIn
              ? S.tr('{p}已登录（长按重新登录/清除标记）',
                  {'p': S.tr(spec.displayName)})
              : S.tr('登录{p}（自己的账号）', {'p': S.tr(spec.displayName)}),
          icon: Icon(
            loggedIn
                ? Icons.check_circle_outline
                : Icons.person_outline,
            size: 20,
          ),
          onPressed: () async {
            final ok = await PlatformLoginPage.show(ctx, spec,
                explain: !loggedIn);
            if (ok) onChanged();
          },
          onLongPress: loggedIn
              ? () async {
                  await PlatformLoginState.setLoggedIn(platformId, false);
                  onChanged();
                }
              : null,
        );
      },
    );
  }
}
