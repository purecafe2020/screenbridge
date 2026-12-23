import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_windows/webview_windows.dart';

import '../core/l10n.dart';
import '../core/web_page.dart';
import '../core/youtube_resolver.dart';
import 'login_confirm.dart';

/// YouTube 登录页（自有账号登录解析用）：在 YouTube 官方
/// 页面里用自己的账号登录一次，登录态只留在 WebView
/// 会话里（App 不读取、不导出、不保存 Cookie），之后游客
/// 解析被机器人检查/要求登录时借这个会话重试。
///
/// Android 走原生可见 WebView Activity（与隐藏解析桥共用
/// Cookie 会话）；Windows 在本页内嵌 WebView2 控件（与隐藏
/// 解析共用同一 WebView2 环境）。Android 登录页用 Firefox
/// UA（桌面 Chrome UA 实测仍被 Google 拦，见
/// youtubeAndroidLoginUa），Windows 用桌面 Chrome UA。
/// 返回 true 表示用户确认登录完成。
class YoutubeLoginPage extends StatefulWidget {
  const YoutubeLoginPage({super.key});

  /// 弹说明 → 打开登录页 → 返回是否登录完成。
  /// [explain] 为 false 时跳过说明（重新登录时用）。
  static Future<bool> show(BuildContext context, {bool explain = true}) async {
    if (explain) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.tr('登录 YouTube（自己的账号）')),
          content: Text(S.tr(
            '游客解析被 YouTube 机器人检查拦下时，可以借你自己的账号重试：请用你自己的账号在 YouTube 官方页面登录一次。登录态只留在这台设备的浏览器会话里，App 不读取、不导出、不保存你的 Cookie；只在游客解析被机器人检查或要求登录时才借用，平时仍走游客解析。付费/会员/私密/年龄限制内容不会因此绕过，拿不到仍如实报错。',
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
    }
    if (Platform.isWindows) {
      final ok = await Navigator.of(context).push<bool>(
        MaterialPageRoute(builder: (_) => const YoutubeLoginPage()),
      );
      return ok ?? false;
    }
    return openWebLoginPage(youtubeHomeUrl, youtubeAndroidLoginUa);
  }

  @override
  State<YoutubeLoginPage> createState() => _YoutubeLoginPageState();
}

class _YoutubeLoginPageState extends State<YoutubeLoginPage> {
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
      await _controller.setUserAgent(youtubeDesktopUa);
      await _controller.loadUrl(youtubeHomeUrl);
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
        title: Text(S.tr('登录 YouTube（自己的账号）')),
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
              S.tr('在 YouTube 官方页面登录后，点右上角「登录完成」'),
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
