import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/l10n.dart';

/// 自建解析后端引导：抖音/快手/小红书/微博/X/Ins/Facebook/Reddit 等平台的
/// 解析需要一个跑在用户自己电脑/NAS 上的后端（项目自带）。这里给最短
/// 路径，完整步骤在仓库 backend/README.md（按钮直达）。
/// 设置页的解析服务弹窗和源流页的平台引导都指向这里，口径只维护一份。
Future<void> showSelfHostGuide(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(S.tr('自建解析后端')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(S.tr(
                '抖音、快手、小红书、微博、X、Instagram、Facebook、Reddit 等平台的分享链接，需要一个跑在你自己电脑或 NAS 上的解析后端（项目自带、免费开源）。App 本身不运营解析服务器，你的链接只发给自己的后端。')),
            const SizedBox(height: 10),
            Text(S.tr('1. 在电脑上装好 Docker，打开项目的 backend 文件夹')),
            const SizedBox(height: 4),
            Text(S.tr(
                '2. 一条命令启动：docker compose up -d --build（Windows 可直接运行 backend 里的 deploy-windows.ps1 一键脚本）')),
            const SizedBox(height: 4),
            Text(S.tr(
                '3. 手机与电脑连同一个 Wi-Fi，在「设置 → 解析服务」里填 http://电脑局域网IP:8080 并保存')),
            const SizedBox(height: 10),
            Text(S.tr(
                '配好后，贴这些平台的分享链接就能直接解析播放。B 站与 YouTube 公开视频 App 内已能直解，不需要后端。')),
            const SizedBox(height: 10),
            Text(
              S.tr('只在自己的局域网内使用，不要把端口映射到公网；个别站点需要的 Cookie 只放在你自己的后端里，不经过 App。'),
              style: const TextStyle(fontSize: 12),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () async {
            await launchUrl(
              Uri.parse(
                  'https://github.com/purecafe2020/screenbridge/blob/main/backend/README.md'),
              mode: LaunchMode.externalApplication,
            );
          },
          child: Text(S.tr('完整部署指南')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(S.tr('明白了')),
        ),
      ],
    ),
  );
}
