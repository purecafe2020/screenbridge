import 'package:flutter/material.dart';

import '../core/version.dart';

/// 关于页：应用定位、当前版本、发展历程时间线。
class AboutPage extends StatelessWidget {
  const AboutPage({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const version = appVersion;
    return Scaffold(
      appBar: AppBar(title: const Text('关于')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 32),
        children: [
          // 头图区
          Center(
            child: Column(
              children: [
                Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Icon(Icons.tv, size: 40, color: cs.primary),
                ),
                const SizedBox(height: 12),
                Text('ScreenBridge',
                    style: Theme.of(context)
                        .textTheme
                        .headlineSmall
                        ?.copyWith(fontWeight: FontWeight.bold)),
                const SizedBox(height: 4),
                Text('版本 $version',
                    style: Theme.of(context).textTheme.bodyMedium),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '把电视或大屏上的画面存下来。连上电视即可截图、录屏；'
                '有自己的直播源，也能直接录原画。电视端不用装任何应用。',
                style: Theme.of(context).textTheme.bodyMedium,
                textAlign: TextAlign.center,
              ),
            ),
          ),
          const SizedBox(height: 24),
          Row(
            children: [
              Icon(Icons.history, size: 20, color: cs.primary),
              const SizedBox(width: 8),
              Text('发展历程',
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w600)),
            ],
          ),
          const SizedBox(height: 12),
          ..._timeline.map((e) => _timelineTile(context, e, cs)),
          const SizedBox(height: 24),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('使用边界',
                      style: Theme.of(context).textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Text(
                    '仅供学习研究与自有版权、已获授权的内容使用。'
                    '不破解、不绕过加密或版权保护，不用于侵犯他人隐私。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Center(
            child: Text(
              '开源地址：github.com/purecafe2020/screenbridge',
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ),
        ],
      ),
    );
  }

  Widget _timelineTile(BuildContext context, _Milestone m, ColorScheme cs) {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 58,
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                m.version,
                style: Theme.of(context)
                    .textTheme
                    .labelMedium
                    ?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
              ),
            ),
          ),
          SizedBox(
            width: 16,
            child: Column(
              children: [
                Container(
                  width: 10,
                  height: 10,
                  margin: const EdgeInsets.only(top: 4),
                  decoration: BoxDecoration(
                    color: cs.primary,
                    shape: BoxShape.circle,
                  ),
                ),
                Expanded(
                  child: Container(width: 2, color: cs.primary.withValues(alpha: 0.3)),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(m.date,
                      style: Theme.of(context)
                          .textTheme
                          .labelSmall
                          ?.copyWith(color: cs.onSurfaceVariant)),
                  const SizedBox(height: 2),
                  Text(m.title,
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                  const SizedBox(height: 3),
                  Text(m.detail,
                      style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Milestone {
  const _Milestone(this.version, this.date, this.title, this.detail);

  final String version;
  final String date;
  final String title;
  final String detail;
}

/// 时间线内容来自仓库真实的 tag 与提交历史。
const List<_Milestone> _timeline = [
  _Milestone('v0.4.0', '2026-12-04', '首个公开版',
      'ADB 无线连接电视、截图、录屏、自动更新；同批加入源流录制与 Windows 桌面端。'),
  _Milestone('v0.5.0', '2026-12-05', '双端一起发',
      '免责声明、连接指南、默认水印与分享全屏；Windows 端支持独立配对。'),
  _Milestone('v0.5.1', '2026-12-05', '修好自动更新',
      '固定 Android 签名密钥，解决更新覆盖安装时的签名冲突。'),
  _Milestone('v0.5.2', '2026-12-05', '安全第一',
      '密钥意外泄露后轮换签名；录像加缩略图预览与如实的保存提示。'),
  _Milestone('v0.5.3', '2026-12-05', '更好用、更轻',
      '源流录制提升为主入口；APK 改为 arm64 单架构，体积从约 51MB 降到 19MB。'),
  _Milestone('v0.5.4', '2026-12-05', '源流看得见',
      '源流录制加常驻预览区，点频道即出画面，可截图、可录视频；新增关于页与发展历程。'),
  _Milestone('v0.5.5', '2026-12-05', '截图更稳',
      '源流取帧改从最新分段抓取，避免直播旧分段过期取不到画面；截图设为主操作。'),
  _Milestone('v0.6.0', '2026-12-05', '源流真正能播',
      '源流内置开源播放器（libmpv），画面真正播放出来再决定截图或录像；播放/暂停/截图/录像集中到画面内，整页可滚动。'),
];
