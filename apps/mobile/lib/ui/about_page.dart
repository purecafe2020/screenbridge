import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/version.dart';
import '../core/l10n.dart';
import '../core/license.dart';
import '../core/support.dart';
import '../core/watermark.dart';

/// 关于页：应用定位、当前版本、授权状态、发展历程时间线。
class AboutPage extends StatefulWidget {
  const AboutPage({super.key});

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  /// 弹出授权码输入框，离线验签。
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
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(S.tr('取消'))),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('激活')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final result = await License.activate(ctrl.text);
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
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.tr('取消'))),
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

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const version = appVersion;
    return Scaffold(
      appBar: AppBar(title: Text(S.tr('关于'))),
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
                Text(S.tr('版本 {v}', {'v': version}),
                    style: Theme.of(context).textTheme.bodyMedium),
              ],
            ),
          ),
          const SizedBox(height: 16),
          // 语言切换
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(S.tr('语言'), style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 8),
                  SegmentedButton<String>(
                    segments: [
                      ButtonSegment(value: 'zh', label: Text(S.tr('中文')), icon: const Icon(Icons.translate)),
                      ButtonSegment(value: 'en', label: const Text('English'), icon: const Icon(Icons.language)),
                    ],
                    selected: {S.lang},
                    onSelectionChanged: (v) => S.setLang(v.first),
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
                        Text(
                          S.tr('个人学习研究免费使用；商用需授权'),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        if (License.current == License.pro)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              S.tr('已绑定本机，卸载重装不影响；可在手机+平板共 2 台设备使用'),
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: Colors.green),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (License.current != License.pro)
                    TextButton(
                      onPressed: _enterLicense,
                      child: Text(S.tr('激活')),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          // 客服邮箱：付费/激活遇到问题时的求助入口
          Card(
            child: ListTile(
              leading: const Icon(Icons.support_agent_outlined),
              title: Text(S.tr('付款或激活遇到问题？')),
              subtitle: const Text(Support.email),
              trailing: const Icon(Icons.copy_outlined, size: 18),
              onTap: () async {
                await Clipboard.setData(const ClipboardData(text: Support.email));
                if (mounted) _snack(S.tr('客服邮箱已复制'));
              },
            ),
          ),
          const SizedBox(height: 16),
          // 水印设置入口
          Card(
            child: ListTile(
              leading: Icon(
                Icons.water_drop_outlined,
                color: License.canRemoveWatermark ? cs.primary : null,
              ),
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
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                S.tr('把电视或大屏上的画面存下来。连上电视即可截图、录屏；有自己的直播源，也能直接录原画。电视端不用装任何应用。'),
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
              Text(S.tr('发展历程'),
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
                  Text(S.tr('使用边界'),
                      style: Theme.of(context).textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Text(
                    S.tr('仅供学习研究与自有版权、已获授权的内容使用。不破解、不绕过加密或版权保护，不用于侵犯他人隐私。'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Center(
            child: Text(
              S.tr('开源地址：github.com/purecafe2020/screenbridge'),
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
final List<_Milestone> _timeline = [
  _Milestone('v0.4.0', '2026-12-04', S.tr('首个公开版'),
      S.tr('ADB 无线连接电视、截图、录屏、自动更新；同批加入源流录制与 Windows 桌面端。')),
  _Milestone('v0.5.0', '2026-12-05', S.tr('双端一起发'),
      S.tr('免责声明、连接指南、默认水印与分享全屏；Windows 端支持独立配对。')),
  _Milestone('v0.5.1', '2026-12-05', S.tr('修好自动更新'),
      S.tr('固定 Android 签名密钥，解决更新覆盖安装时的签名冲突。')),
  _Milestone('v0.5.2', '2026-12-05', S.tr('安全第一'),
      S.tr('密钥意外泄露后轮换签名；录像加缩略图预览与如实的保存提示。')),
  _Milestone('v0.5.3', '2026-12-05', S.tr('更好用、更轻'),
      S.tr('源流录制提升为主入口；APK 改为 arm64 单架构，体积从约 51MB 降到 19MB。')),
  _Milestone('v0.5.4', '2026-12-05', S.tr('源流看得见'),
      S.tr('源流录制加常驻预览区，点频道即出画面，可截图、可录视频；新增关于页与发展历程。')),
  _Milestone('v0.5.5', '2026-12-05', S.tr('截图更稳'),
      S.tr('源流取帧改从最新分段抓取，避免直播旧分段过期取不到画面；截图设为主操作。')),
  _Milestone('v0.6.0', '2026-12-05', S.tr('源流真正能播'),
      S.tr('源流内置开源播放器（libmpv），画面真正播放出来再决定截图或录像；播放/暂停/截图/录像集中到画面内，整页可滚动。')),
  _Milestone('v0.7.0', '2026-12-06', S.tr('中英双语与授权边界'),
      S.tr('全 App 中英双语、入口按语言切换优先级；频道分页每页20条；明确个人免费/商用需授权的许可边界。')),
  _Milestone('v0.7.1', '2026-12-06', S.tr('功能分层与注册版'),
      S.tr('个人免费版锁平台/网盘解析与水印自定义；注册码离线验签打通；注册版可改水印文字或关闭水印。')),
  _Milestone('v0.7.2', '2026-12-06', S.tr('接入 Gumroad 自动验证'),
      S.tr('国外注册码改走 Gumroad 联网验证，区分码无效与网络不通；国内码继续离线验签。')),
  _Milestone('v0.8.0', '2026-12-07', S.tr('商业化就绪'),
      S.tr('国内码联网激活一码限2台、卸载重装不占名额；全 App 中英双语补齐；新增客服邮箱；修正 Gumroad 商品 ID。')),
  _Milestone('v0.9.0', '2026-12-07', S.tr('国内可用与三合一'),
      S.tr('国内网络连不上时离线兜底激活；首页加设置入口、语言切换提速；源流改统一地址栏自动识别来源并给针对性引导。')),
];
