import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_windows/webview_windows.dart';

import '../core/l10n.dart';
import '../core/web_page.dart';
import '../core/wechat_channels_resolver.dart';
import 'login_confirm.dart';

/// 腾讯元宝登录页（视频号解析用）：在腾讯官方页面里用自己的
/// 账号登录一次，登录态只留在 WebView 会话里（App 不读取、
/// 不导出 Cookie），之后贴视频号链接即可解析。
///
/// Android 走原生可见 WebView Activity（与隐藏解析桥共用
/// Cookie 会话）；Windows 在本页内嵌 WebView2 控件（与隐藏
/// 解析共用同一 WebView2 环境）。
/// 返回 true 表示用户确认登录完成。
class YuanbaoLoginPage extends StatefulWidget {
  const YuanbaoLoginPage({super.key});

  /// 弹说明 → 打开登录页 → 返回是否登录完成。
  static Future<bool> show(BuildContext context) async {
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('登录腾讯元宝')),
        content: Text(S.tr(
          '解析微信视频号需要借用腾讯元宝的解析能力：请用你自己的账号在腾讯官方页面登录一次。登录态只留在这台设备的浏览器会话里，App 不读取、不上传你的 Cookie；之后贴视频号链接即可解析播放/下载。只解你自己能看的公开内容，付费/私密内容不绕过。',
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(S.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('去登录')),
          ),
        ],
      ),
    );
    if (go != true || !context.mounted) return false;
    if (Platform.isWindows) {
      final ok = await Navigator.of(context).push<bool>(
        MaterialPageRoute(builder: (_) => const YuanbaoLoginPage()),
      );
      return ok ?? false;
    }
    return openWebLoginPage(
        WechatChannelsResolver.yuanbaoHome, WechatChannelsResolver.desktopUa);
  }

  @override
  State<YuanbaoLoginPage> createState() => _YuanbaoLoginPageState();
}

class _YuanbaoLoginPageState extends State<YuanbaoLoginPage> {
  final _controller = WebviewController();
  bool _ready = false;
  String _error = '';

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      final version = await WebviewController.getWebViewVersion();
      if (version == null) {
        setState(() => _error = S.tr(
            '这台 Windows 电脑没有安装 WebView2 运行时，无法打开登录页。请安装微软 WebView2 Runtime 后重试。'));
        return;
      }
      await _controller.initialize();
      // OAuth 第三方登录弹窗放行（包默认即 allow，显式写明
      // 防包升级改默认后登录弹窗被吞）。
      await _controller
          .setPopupWindowPolicy(WebviewPopupWindowPolicy.allow);
      await _controller.setUserAgent(WechatChannelsResolver.desktopUa);
      await _controller.loadUrl(WechatChannelsResolver.yuanbaoHome);
      if (mounted) setState(() => _ready = true);
    } catch (e) {
      if (mounted) {
        setState(() => _error = S.tr('登录页打开失败：{e}', {'e': '$e'}));
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(S.tr('登录腾讯元宝')),
        actions: [
          TextButton(
            // 弱校验：误点不直接算登录完成（见 login_confirm.dart）。
            onPressed: () async {
              if (await confirmLoginDone(context) && context.mounted) {
                Navigator.pop(context, true);
              }
            },
            child: Text(S.tr('登录完成')),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Text(
              S.tr('在腾讯官方页面登录后，点右上角「登录完成」'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          Expanded(
            child: _error.isNotEmpty
                ? Center(child: Text(_error))
                : _ready
                    ? Webview(_controller)
                    : const Center(child: CircularProgressIndicator()),
          ),
        ],
      ),
    );
  }
}
