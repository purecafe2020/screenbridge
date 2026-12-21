import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/app_theme.dart';
import '../core/background_audio.dart';
import '../core/l10n.dart';
import '../core/license.dart';
import '../core/parse_backend.dart';
import '../core/playback_probe.dart' show ManualProxy;
import '../core/self_host.dart';
import '../core/web_page.dart';
import '../core/media_cache.dart';
import '../core/channel_fav.dart';
import '../core/play_history.dart';
import '../core/save_location.dart';
import '../core/share_gallery.dart';
import '../core/growth.dart';
import '../core/pricing.dart';
import '../core/support.dart';
import '../core/updater.dart';
import '../core/watermark.dart';
import '../core/youtube_login_state.dart';
import 'self_host_guide.dart';
import 'share_gallery_page.dart';
import 'youtube_login_page.dart';

/// 设置页：语言、授权、水印、客服统一在这里。
/// About 页只做应用信息与发展历程展示。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  /// 更新包保存位置的操作菜单：改位置 / 打开或复制 / 恢复默认。
  Future<void> _updateDirActions(String currentPath) async {
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(S.tr('更新包保存位置')),
        children: [
          if (Platform.isWindows)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, 'pick'),
              child: Text(S.tr('选择文件夹…')),
            ),
          if (Platform.isAndroid)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, 'choose'),
              child: Text(S.tr('选择下载位置…')),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, 'open'),
            child: Text(Platform.isWindows ? S.tr('打开文件夹') : S.tr('复制路径')),
          ),
          if (Updater.isCustomDir)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, 'reset'),
              child: Text(S.tr('恢复默认位置')),
            ),
        ],
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'pick':
        final picked = await Updater.pickDirectoryWindows();
        if (picked != null) {
          await Updater.setCustomDir(picked);
          if (mounted) {
            setState(() {});
            _snack(S.tr('更新包将下载到新位置'));
          }
        }
      case 'choose':
        await _chooseAndroidUpdateDir();
      case 'open':
        if (Platform.isWindows) {
          await Process.start('explorer', [currentPath]);
        } else {
          await Clipboard.setData(ClipboardData(text: currentPath));
          if (mounted) _snack(S.tr('路径已复制'));
        }
      case 'reset':
        await Updater.setCustomDir('');
        if (mounted) {
          setState(() {});
          _snack(S.tr('已恢复默认位置'));
        }
    }
  }

  /// Android 选位置：任意文件夹授权给的是 URI、装不了 APK，只在两个
  /// 真实路径之间选——应用内部目录（默认）/ 手机存储的应用目录。
  Future<void> _chooseAndroidUpdateDir() async {
    final defPath = (await Updater.defaultUpdateDir()).path;
    final extPath = await Updater.externalUpdateDirPath();
    if (!mounted) return;
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(S.tr('选择下载位置')),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, defPath),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(S.tr('应用内部目录（默认）')),
                Text(defPath, style: Theme.of(ctx).textTheme.bodySmall),
              ],
            ),
          ),
          if (extPath != null)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, extPath),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(S.tr('手机存储（应用目录）')),
                  Text(extPath, style: Theme.of(ctx).textTheme.bodySmall),
                ],
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await Updater.setCustomDir(picked == defPath ? '' : picked);
    setState(() {});
    _snack(S.tr('更新包将下载到新位置'));
  }

  /// 分享推广：系统分享面板；不可用时退化为复制文案。
  Future<void> _shareApp() async {
    try {
      await SharePlus.instance.share(ShareParams(text: Growth.promoText));
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: Growth.promoText));
      if (mounted) _snack(S.tr('推广文案已复制，去粘贴分享吧'));
    }
  }

  /// 弹出授权码输入框。
  Future<void> _enterLicense() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('输入商用授权码')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'License Key',
            hintText: 'SBPRO-... / Gumroad key',
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(S.tr('取消'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(S.tr('激活'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final result = await License.activate(ctrl.text);
    if (!mounted) return;
    setState(() {});
    switch (result) {
      case LicenseResult.ok:
        _snack(S.tr('商用许可已激活'));
        break;
      case LicenseResult.offlineActivated:
        _snack(S.tr('已离线激活（国内网络暂不可达），功能已解锁'));
        break;
      case LicenseResult.offline:
        _snack(S.tr('无法连接网络验证，请检查网络后重试'));
        break;
      case LicenseResult.invalid:
        _snack(S.tr('授权码无效或已过期'));
        break;
      case LicenseResult.limit:
        _snack(S.tr('这个授权码的激活设备数已达上限（2 台）'));
        break;
    }
  }

  /// 水印设置：免费版引导升级，注册版可改文字/关闭水印。
  Future<void> _enterWatermarkSettings() async {
    if (!License.canRemoveWatermark) {
      _snack(S.tr('自定义/关闭水印是注册版功能'));
      await _enterLicense();
      return;
    }
    final textCtrl = TextEditingController(text: Watermark.text);
    bool enabled = Watermark.enabled;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(S.tr('水印设置')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                title: Text(S.tr('加水印')),
                value: enabled,
                onChanged: (v) => setDlg(() => enabled = v),
              ),
              TextField(
                controller: textCtrl,
                enabled: enabled,
                decoration: InputDecoration(labelText: S.tr('水印文字')),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () async {
                final nav = Navigator.of(ctx);
                await Watermark.reset();
                if (mounted) setState(() {});
                nav.pop();
              },
              child: Text(S.tr('恢复默认')),
            ),
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: Text(S.tr('取消'))),
            FilledButton(
              onPressed: () async {
                final nav = Navigator.of(ctx);
                await Watermark.save(text: textCtrl.text, enabled: enabled);
                if (mounted) setState(() {});
                nav.pop();
                _snack(S.tr('水印设置已保存'));
              },
              child: Text(S.tr('保存')),
            ),
          ],
        ),
      ),
    );
  }


  /// 离线缓存文件夹：Windows 选文件夹 / 恢复默认。
  Future<void> _enterCacheDir() async {
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(S.tr('离线缓存文件夹')),
        children: [
          if (Platform.isWindows)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, 'pick'),
              child: Text(S.tr('选择文件夹…')),
            ),
          if (MediaCache.isCustomDir)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, 'reset'),
              child: Text(S.tr('恢复默认位置')),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('取消')),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'pick') {
      final path = await Updater.pickDirectoryWindows();
      if (path != null && path.isNotEmpty) {
        await MediaCache.setCustomDir(path);
        if (mounted) setState(() {});
      }
    } else if (action == 'reset') {
      await MediaCache.useDefaultDir();
      if (mounted) setState(() {});
    }
  }

  /// 保存位置：注册版可授权自定义文件夹，免费版固定相册。
  Future<void> _enterSaveLocation() async {
    if (!SaveLocation.canUseCustom) {
      _snack(S.tr('自定义保存目录是注册版功能'));
      await _enterLicense();
      return;
    }
    if (!SaveLocation.isCustom) {
      final name = await SaveLocation.pickFolder();
      if (!mounted) return;
      if (name == null) {
        _snack(S.tr('已取消选择文件夹'));
      } else {
        setState(() {});
        _snack(S.tr('保存目录已设为：{n}', {'n': name}));
      }
      return;
    }
    // 已是自定义目录，点它恢复默认相册
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('保存位置')),
        content:
            Text(S.tr('当前：{n}。要改回系统相册吗？', {'n': SaveLocation.displayName})),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(S.tr('取消'))),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(S.tr('改回相册'))),
        ],
      ),
    );
    if (ok == true) {
      await SaveLocation.useAlbum();
      if (mounted) setState(() {});
    }
  }

  /// 解析服务（可选）：配置后贴分享链接可自动换直链；留空 = 仅引导模式。
  Future<void> _enterParseBackend() async {
    final ctrl = TextEditingController(text: ParseBackend.url);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('解析服务')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctrl,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                labelText: S.tr('服务根地址'),
                hintText: 'https://your-parser.example.com',
              ),
            ),
            const SizedBox(height: 8),
            Text(
              S.tr(
                  '兼容 /parser?url= 接口（如 netdisk-fast-download 及其兼容站点）。配置后，贴的分享链接会发送给该服务换取直链，请只填你信任的服务；留空则保持引导模式。'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => showSelfHostGuide(ctx),
                child: Text(S.tr('如何自建解析后端？')),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () async {
              final nav = Navigator.of(ctx);
              await ParseBackend.save('');
              if (mounted) setState(() {});
              nav.pop();
              _snack(S.tr('解析服务已清除'));
            },
            child: Text(S.tr('清除')),
          ),
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: Text(S.tr('取消'))),
          FilledButton(
            onPressed: () async {
              final nav = Navigator.of(ctx);
              await ParseBackend.save(ctrl.text);
              if (mounted) setState(() {});
              nav.pop();
              _snack(S.tr('解析服务已保存'));
            },
            child: Text(S.tr('保存')),
          ),
        ],
      ),
    );
  }


  /// 自建零门槛：粘贴配对码（网关 /pair/start 生成，可做
  /// 二维码内容）一键配置解析服务，并拿到 Cookie 上传 token。
  String _uploadToken = '';
  Future<void> _pairSelfHost() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('配对自建网关')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(S.tr('在你的网关上生成配对码后粘贴到这里，自动配置解析服务。配对码一次性、10 分钟有效。')),
          TextField(controller: ctrl, decoration: const InputDecoration(hintText: 'screenbridge://pair?url=...&token=...')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(S.tr('取消'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(S.tr('配对'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final payload = PairingPayload.parse(ctrl.text);
    if (payload == null) { _snack(S.tr('配对码格式不对')); return; }
    try {
      _uploadToken = await SelfHostClient().claimPairing(payload);
      await ParseBackend.save(payload.gatewayUrl);
      if (mounted) setState(() {});
      _snack(S.tr('配对成功，解析服务已配置'));
    } catch (e) {
      _snack(S.tr('配对失败：{e}', {'e': '$e'}));
    }
  }

  /// App 内登录取 Cookie → 用户显式同意后只发自己的网关。
  Future<void> _cookieLogin(CookieLoginTarget target) async {
    if (!ParseBackend.configured) {
      _snack(S.tr('先配对或填写解析服务地址'));
      return;
    }
    if (_uploadToken.isEmpty) {
      _snack(S.tr('先完成配对，拿到上传凭证'));
      return;
    }
    final consent = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('发送 Cookie 到你的网关？')),
        content: Text(S.tr('将打开 {name} 官方页面登录你自己的账号。登录后，该站 Cookie 只发送到你配置的网关 {url}，不发往任何第三方。', {'name': target.name, 'url': ParseBackend.url})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(S.tr('取消'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(S.tr('同意并登录'))),
        ],
      ),
    );
    if (consent != true || !mounted) return;
    final header = await openCookieLoginPage(target.loginUrl,
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36');
    if (!mounted) return;
    if (header.isEmpty) { _snack(S.tr('未取到 Cookie（未登录或已取消）')); return; }
    try {
      final n = await SelfHostClient().uploadCookies(
        gatewayUrl: ParseBackend.url,
        uploadToken: _uploadToken,
        netscape: cookiesToNetscape(header, target.cookieDomain),
        consent: true,
      );
      _uploadToken = '';
      _snack(S.tr('已发送 {n} 条 Cookie 到你的网关', {'n': '$n'}));
    } catch (e) {
      _snack(S.tr('发送失败：{e}', {'e': '$e'}));
    }
  }

  /// YouTube 自有账号登录解析：未开启时走说明→官方登录页；
  /// 已开启时可重新登录或停用。停用只关本机开关、不再借
  /// 登录态解析，WebView 里的登录会话本身不会被清除——
  /// 文案如实说明，彻底退出要在登录页里于 YouTube 页面内
  /// 退出账号。
  Future<void> _youtubeLogin() async {
    final enabled = await YoutubeLoginState.isEnabled();
    if (!mounted) return;
    if (!enabled) {
      final ok = await YoutubeLoginPage.show(context);
      if (!mounted) return;
      if (ok) {
        await YoutubeLoginState.setEnabled(true);
        if (mounted) setState(() {});
        _snack(S.tr('已开启登录解析：游客解析被机器人检查时将借你的账号重试'));
      }
      return;
    }
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('登录 YouTube（自己的账号）')),
        content: Text(S.tr(
          '当前已登录（本机）。游客解析被机器人检查或要求登录时，会借这台设备浏览器会话里的登录态重试；App 不读取、不导出 Cookie。停用只是不再借登录态解析，不会清除浏览器会话里的登录状态；如需彻底退出，请点「重新登录」打开页面后在 YouTube 页面内退出账号。',
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('取消')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'disable'),
            child: Text(S.tr('停用登录解析')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'relogin'),
            child: Text(S.tr('重新登录')),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'disable') {
      await YoutubeLoginState.setEnabled(false);
      if (mounted) setState(() {});
      _snack(S.tr('已停用登录解析（浏览器会话里的登录状态未清除）'));
    } else if (action == 'relogin') {
      final ok = await YoutubeLoginPage.show(context, explain: false);
      if (!mounted) return;
      if (ok) {
        await YoutubeLoginState.setEnabled(true);
        if (mounted) setState(() {});
        _snack(S.tr('已开启登录解析：游客解析被机器人检查时将借你的账号重试'));
      }
    }
  }

  Future<void> _pickCookieTarget() async {
    final target = await showDialog<CookieLoginTarget>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(S.tr('登录取 Cookie')),
        children: [
          for (final t in cookieLoginTargets)
            SimpleDialogOption(onPressed: () => Navigator.pop(ctx, t), child: Text(t.name)),
        ],
      ),
    );
    if (target != null && mounted) await _cookieLogin(target);
  }

  /// 手动代理：系统代理检测不到（浏览器单独代理等）时由
  /// 用户明确填写，解析/播放/探针共用。凭据脱敏显示。
  Future<void> _enterManualProxy() async {
    final initial = ManualProxy.maskedDisplay;
    final ctrl = TextEditingController(text: initial);
    String? error;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(S.tr('手动代理')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctrl,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: S.tr('代理地址'),
                  hintText: '127.0.0.1:7890',
                  errorText: error,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                S.tr('检测不到系统代理时填这里（如浏览器单独走代理）。格式 host:端口，可带账号密码 user:pass@host:端口；只支持 http/https 代理。设置后解析与播放都经此代理，国内与局域网仍直连；留空清除回自动检测。'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          actions: [
            if (ManualProxy.configured)
              TextButton(
                onPressed: () async {
                  final nav = Navigator.of(ctx);
                  await ManualProxy.clear();
                  if (mounted) setState(() {});
                  nav.pop();
                  _snack(S.tr('手动代理已清除，回自动检测'));
                },
                child: Text(S.tr('清除')),
              ),
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(S.tr('取消'))),
            FilledButton(
              onPressed: () async {
                final nav = Navigator.of(ctx);
                final text = ctrl.text.trim();
                // 脱敏显示未改动：保持已存凭据，不覆盖
                if (ManualProxy.configured && text == initial) {
                  nav.pop();
                  return;
                }
                if (text.isEmpty) {
                  await ManualProxy.clear();
                  if (mounted) setState(() {});
                  nav.pop();
                  _snack(S.tr('手动代理已清除，回自动检测'));
                  return;
                }
                final err = await ManualProxy.save(text);
                if (err != null) {
                  setDlg(() => error = S.tr('代理地址格式不对：{e}', {
                        'e': switch (err) {
                          'scheme' => S.tr('只支持 http/https 代理'),
                          'port' => S.tr('必须带端口（1-65535）'),
                          'host' => S.tr('主机名无效'),
                          'path' => S.tr('不要带路径'),
                          _ => S.tr('请按 host:端口 填写'),
                        },
                      }));
                  return;
                }
                if (mounted) setState(() {});
                nav.pop();
                _snack(S.tr('手动代理已保存，解析与播放将经此代理'));
              },
              child: Text(S.tr('保存')),
            ),
          ],
        ),
      ),
    );
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }


  /// 收藏 / 缓存 / 历史记录：用户自己管理，逐条删或清空。
  Future<void> _recordsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(S.tr('收藏与缓存记录')),
          content: SizedBox(
            width: 420,
            child: ListView(
              shrinkWrap: true,
              children: [
                Text(S.tr('收藏（{n}）', {'n': '${ChannelFav.keys.length}'}),
                    style: Theme.of(ctx).textTheme.titleSmall),
                for (final k in ChannelFav.keys)
                  ListTile(
                    dense: true,
                    title: Text(k.split('|').first,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline, size: 18),
                      onPressed: () async {
                        await ChannelFav.removeKey(k);
                        setLocal(() {});
                      },
                    ),
                  ),
                const Divider(),
                Text(S.tr('离线缓存（{n}）', {'n': '${MediaCache.items.length}'}),
                    style: Theme.of(ctx).textTheme.titleSmall),
                for (final e in MediaCache.items)
                  ListTile(
                    dense: true,
                    title: Text(e.name,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                        '${(e.sizeBytes / 1048576).toStringAsFixed(1)} MB'),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline, size: 18),
                      onPressed: () async {
                        await MediaCache.remove(e.key);
                        setLocal(() {});
                      },
                    ),
                  ),
                const Divider(),
                Text(S.tr('播放历史（{n}）', {'n': '${PlayHistory.items.length}'}),
                    style: Theme.of(ctx).textTheme.titleSmall),
                for (final e in PlayHistory.items)
                  ListTile(
                    dense: true,
                    title: Text(e.name,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline, size: 18),
                      onPressed: () async {
                        await PlayHistory.remove(e.url);
                        setLocal(() {});
                      },
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await PlayHistory.clear();
                setLocal(() {});
              },
              child: Text(S.tr('清空历史')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(S.tr('关闭')),
            ),
          ],
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(S.tr('设置'))),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 32),
        children: [
          // 语言
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(S.tr('语言 / Language'),
                      style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 8),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(
                          value: 'zh',
                          label: Text('中文'),
                          icon: Icon(Icons.translate)),
                      ButtonSegment(
                          value: 'en',
                          label: Text('English'),
                          icon: Icon(Icons.language)),
                    ],
                    selected: {S.lang},
                    onSelectionChanged: (v) => S.setLang(v.first),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          // 外观（默认浅色，可切深色 / 跟随系统；选择持久化，见 ThemePrefs）
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(S.tr('外观'),
                      style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 8),
                  SegmentedButton<ThemeChoice>(
                    showSelectedIcon: false,
                    segments: [
                      ButtonSegment(
                        value: ThemeChoice.system,
                        label: Text(S.tr('跟随系统')),
                        icon: const Icon(Icons.brightness_auto_outlined),
                      ),
                      ButtonSegment(
                        value: ThemeChoice.light,
                        label: Text(S.tr('浅色')),
                        icon: const Icon(Icons.light_mode_outlined),
                      ),
                      ButtonSegment(
                        value: ThemeChoice.dark,
                        label: Text(S.tr('深色')),
                        icon: const Icon(Icons.dark_mode_outlined),
                      ),
                    ],
                    selected: {ThemePrefs.choice},
                    onSelectionChanged: (v) => ThemePrefs.set(v.first),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          // 授权状态
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Row(
                children: [
                  Icon(
                    License.current == License.pro
                        ? Icons.verified
                        : Icons.person_outline,
                    color: License.current == License.pro ? Colors.green : null,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(License.statusText(),
                            style: Theme.of(context).textTheme.titleSmall),
                        Text(S.tr('个人学习研究免费使用；商用需授权'),
                            style: Theme.of(context).textTheme.bodySmall),
                        if (License.current == License.pro)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              S.tr('已绑定本机，卸载重装不影响；可在手机+平板共 2 台设备使用'),
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: Colors.green),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (License.current != License.pro)
                    TextButton(
                        onPressed: _enterLicense, child: Text(S.tr('激活'))),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          // 推广入口（早期阶段性工具）：Star 达封存线后推广两行自动隐藏；
          // Pro 入口只对未开通者显示（解析是核心卖点，给它一个直达入口）
          if (!Growth.sealed || !License.isPro) ...[
            Card(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!Growth.sealed) ...[
                    ListTile(
                      leading: const Icon(Icons.star_outline),
                      title: Text(S.tr('给项目点个 Star')),
                      subtitle:
                          Text(S.tr('在 GitHub 上鼓励一下，帮更多人发现 ScreenBridge')),
                      trailing: const Icon(Icons.open_in_new, size: 18),
                      onTap: () async {
                        await launchUrl(
                          Uri.parse(Growth.repoUrl),
                          mode: LaunchMode.externalApplication,
                        );
                      },
                    ),
                    ListTile(
                      leading: const Icon(Icons.campaign_outlined),
                      title: Text(S.tr('把 ScreenBridge 推荐给朋友')),
                      subtitle: Text(S.tr('电视截图、源流解析、一键分发，分享给用得上的人')),
                      trailing: const Icon(Icons.share_outlined, size: 18),
                      onTap: _shareApp,
                    ),
                  ],
                  if (!License.isPro)
                    ListTile(
                      leading: const Icon(Icons.workspace_premium_outlined),
                      title: Text(S.tr('开通解析会员（Pro）')),
                      subtitle: Text(
                          '${S.tr('解锁平台/网盘解析、整文件下载与全部注册版功能')} · ${S.tr('一次性买断 {p}', {
                            'p': Pricing.buyoutShort
                          })}'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _enterLicense,
                    ),
                ],
              ),
            ),
            const SizedBox(height: 16),
          ],
          // 保存位置
          Card(
            child: ListTile(
              leading: Icon(Icons.folder_outlined,
                  color: SaveLocation.canUseCustom ? cs.primary : null),
              title: Text(S.tr('保存位置')),
              subtitle: Text(S.tr('当前：{n}', {'n': SaveLocation.displayName})),
              trailing: SaveLocation.canUseCustom
                  ? const Icon(Icons.chevron_right)
                  : const Icon(Icons.lock_outline, size: 18),
              onTap: _enterSaveLocation,
            ),
          ),
          const SizedBox(height: 16),
          // 离线缓存文件夹：用户指定，缓存文件断网可播
          Card(
            child: ListTile(
              leading: const Icon(Icons.offline_pin_outlined),
              title: Text(S.tr('离线缓存文件夹')),
              subtitle: FutureBuilder<String>(
                future: MediaCache.cacheDirPath(),
                builder: (_, snap) => Text(S.tr(
                    '当前：{p}（{n} 个文件，约 {gb} GB）', {
                  'p': snap.data ?? '…',
                  'n': '${MediaCache.items.length}',
                  'gb': (MediaCache.totalBytes / 1073741824)
                      .toStringAsFixed(2),
                })),
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _enterCacheDir,
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: const Icon(Icons.bookmarks_outlined),
              title: Text(S.tr('收藏与缓存记录')),
              subtitle: Text(S.tr('收藏 {f} · 缓存 {c} · 历史 {h}，可逐条删除',
                  {
                    'f': '${ChannelFav.keys.length}',
                    'c': '${MediaCache.items.length}',
                    'h': '${PlayHistory.items.length}',
                  })),
              trailing: const Icon(Icons.chevron_right),
              onTap: _recordsDialog,
            ),
          ),
          const SizedBox(height: 16),
          // 解析服务（可选）：贴分享链接自动换直链的后端
          Card(
            child: ListTile(
              leading: const Icon(Icons.link_outlined),
              title: Text(S.tr('解析服务（可选）')),
              subtitle: Text(ParseBackend.configured
                  ? S.tr('已配置：{u}', {'u': ParseBackend.url})
                  : S.tr('未配置：贴分享链接时仅显示获取直链的引导')),
              trailing: const Icon(Icons.chevron_right),
              onTap: _enterParseBackend,
            ),
          ),
          Card(
            child: Column(children: [
              ListTile(
                leading: const Icon(Icons.qr_code_2_outlined),
                title: Text(S.tr('配对自建网关')),
                subtitle: Text(S.tr('粘贴配对码一键配置，免手填地址')),
                onTap: _pairSelfHost,
              ),
              ListTile(
                leading: const Icon(Icons.cookie_outlined),
                title: Text(S.tr('登录取 Cookie')),
                subtitle: Text(S.tr('登录自己的账号，Cookie 只发往你的网关')),
                onTap: _pickCookieTarget,
              ),
            ]),
          ),
          // YouTube 自有账号登录解析（仅 Android/Windows 有
          // WebView 会话可借）：游客被机器人检查时的回退。
          if (Platform.isAndroid || Platform.isWindows) ...[
            const SizedBox(height: 16),
            Card(
              child: ListTile(
                leading: const Icon(Icons.account_circle_outlined),
                title: Text(S.tr('登录 YouTube（自己的账号）')),
                subtitle: FutureBuilder<bool>(
                  future: YoutubeLoginState.isEnabled(),
                  builder: (_, snap) => Text(snap.data == true
                      ? S.tr('已登录（本机）：游客被机器人检查时借你的账号重试')
                      : S.tr('未登录：游客解析被机器人检查时可借你的账号重试')),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: _youtubeLogin,
              ),
            ),
          ],
          const SizedBox(height: 16),
          // 手动代理：检测不到系统代理时的明确出口
          Card(
            child: ListTile(
              leading: const Icon(Icons.vpn_lock_outlined),
              title: Text(S.tr('手动代理')),
              subtitle: Text(ManualProxy.configured
                  ? S.tr('已设置：{u}（覆盖自动检测）',
                      {'u': ManualProxy.maskedDisplay})
                  : S.tr('未设置：自动检测系统代理')),
              trailing: const Icon(Icons.chevron_right),
              onTap: _enterManualProxy,
            ),
          ),
          const SizedBox(height: 16),
          // 更新包保存位置：显示当前目录，点开可改（Windows 任意文件夹；
          // Android 在两个真实路径之间选）、可打开/复制、可恢复默认
          Card(
            child: FutureBuilder<String>(
              future: Updater.updateDirPath(),
              builder: (ctx, snap) {
                final dirPath = snap.data ?? '';
                return ListTile(
                  leading: const Icon(Icons.system_update_outlined),
                  title: Text(S.tr('更新包保存位置')),
                  subtitle: Text(
                    dirPath.isEmpty ? S.tr('更新包会下载到这个文件夹') : dirPath,
                  ),
                  trailing: const Icon(Icons.chevron_right, size: 18),
                  onTap: () {
                    if (dirPath.isNotEmpty) _updateDirActions(dirPath);
                  },
                );
              },
            ),
          ),
          const SizedBox(height: 16),
          // 作品墙入口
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
          // 分享后本地处理
          Card(
            child: SwitchListTile(
              secondary: const Icon(Icons.delete_outline),
              title: Text(S.tr('分享后保留本地文件')),
              subtitle: Text(S.tr(
                ShareGallery.keepLocal
                    ? '已开启：分享后原文件保留在本机'
                    : '默认：分享后清理本地原文件，不占空间',
              )),
              value: ShareGallery.keepLocal,
              onChanged: (v) async {
                await ShareGallery.setKeepLocal(v);
                if (mounted) setState(() {});
              },
            ),
          ),
          const SizedBox(height: 16),
          // 熄屏/后台播放（Pro 权益；免费版显示锁定态）
          Card(
            child: SwitchListTile(
              secondary: Icon(Icons.headphones_outlined,
                  color: License.canBackgroundPlay ? cs.primary : null),
              title: Text(S.tr('熄屏播放')),
              subtitle: Text(
                License.canBackgroundPlay
                    ? (BgPlayPrefs.enabled
                        ? S.tr('已开启：熄屏/切后台不断声，通知栏可控制')
                        : S.tr('已关闭：切后台自动暂停'))
                    : S.tr('解析会员（Pro）权益：熄屏不断声 + 睡眠定时'),
              ),
              value: License.canBackgroundPlay && BgPlayPrefs.enabled,
              onChanged: (v) async {
                if (!License.canBackgroundPlay) {
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                    content: Text(S.tr('熄屏播放是解析会员（Pro）权益')),
                  ));
                  return;
                }
                await BgPlayPrefs.save(v);
                if (mounted) setState(() {});
              },
            ),
          ),
          const SizedBox(height: 16),
          // 水印设置
          Card(
            child: ListTile(
              leading: Icon(Icons.water_drop_outlined,
                  color: License.canRemoveWatermark ? cs.primary : null),
              title: Text(S.tr('水印设置')),
              subtitle: Text(
                License.canRemoveWatermark
                    ? (Watermark.enabled
                        ? S.tr('当前：{t}', {'t': Watermark.text})
                        : S.tr('当前：已关闭'))
                    : S.tr('注册版可自定义或关闭水印'),
              ),
              trailing: License.canRemoveWatermark
                  ? const Icon(Icons.chevron_right)
                  : const Icon(Icons.lock_outline, size: 18),
              onTap: _enterWatermarkSettings,
            ),
          ),
          const SizedBox(height: 16),
          // 客服邮箱
          Card(
            child: ListTile(
              leading: const Icon(Icons.support_agent_outlined),
              title: Text(S.tr('付款或激活遇到问题？')),
              subtitle: const Text(Support.email),
              trailing: const Icon(Icons.copy_outlined, size: 18),
              onTap: () async {
                await Clipboard.setData(
                    const ClipboardData(text: Support.email));
                if (mounted) _snack(S.tr('客服邮箱已复制'));
              },
            ),
          ),
        ],
      ),
    );
  }
}
