import 'package:flutter/material.dart';

import '../core/l10n.dart';
import '../core/profile.dart';
import 'about_page.dart';
import 'settings_page.dart';
import 'share_gallery_page.dart';

/// 「我的」：个人内容的一级入口（主页右上角头像图标直达，不再埋在
/// 设置里）。这里能改昵称/签名——分享卡片页脚署的就是这个名字；
/// 也汇总了我的分享、设置、关于几个常用去处。
class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  Future<void> _editProfile() async {
    final nameCtrl = TextEditingController(text: Profile.displayName);
    final sigCtrl = TextEditingController(text: Profile.signature);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('编辑个人资料')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtrl,
              autofocus: true,
              maxLength: 20,
              decoration: InputDecoration(
                labelText: S.tr('昵称'),
                hintText: S.tr('分享卡片上署你的名字'),
              ),
            ),
            TextField(
              controller: sigCtrl,
              maxLength: 40,
              decoration: InputDecoration(
                labelText: S.tr('签名'),
                hintText: S.tr('一句话介绍自己（可选）'),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(S.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('保存')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await Profile.save(nameCtrl.text, sigCtrl.text);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final name = Profile.hasName ? Profile.displayName : S.tr('还没设置昵称');
    return Scaffold(
      appBar: AppBar(title: Text(S.tr('我的'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: ListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              leading: CircleAvatar(
                radius: 26,
                backgroundColor: cs.primaryContainer,
                child: Text(
                  Profile.hasName
                      ? Profile.displayName.characters.first
                      : '?',
                  style: TextStyle(
                    fontSize: 22,
                    color: cs.onPrimaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              title: Text(name,
                  style: Theme.of(context).textTheme.titleMedium),
              subtitle: Text(
                Profile.signature.isNotEmpty
                    ? Profile.signature
                    : S.tr('点右侧编辑，分享卡片会署上你的名字'),
              ),
              trailing: IconButton(
                icon: const Icon(Icons.edit_outlined),
                tooltip: S.tr('编辑个人资料'),
                onPressed: _editProfile,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: Text(S.tr('我的分享')),
              subtitle: Text(S.tr('回看分享过的画面，只留小图不占空间')),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const ShareGalleryPage(),
              )),
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: const Icon(Icons.settings_outlined),
              title: Text(S.tr('设置')),
              subtitle: Text(S.tr('语言、授权、水印、保存位置等')),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const SettingsPage(),
              )),
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: const Icon(Icons.info_outline),
              title: Text(S.tr('关于 ScreenBridge')),
              subtitle: Text(S.tr('版本与发展历程')),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const AboutPage(),
              )),
            ),
          ),
        ],
      ),
    );
  }
}
