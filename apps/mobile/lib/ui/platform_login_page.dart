import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_windows/webview_windows.dart';

import '../core/l10n.dart';
import '../core/platform_login.dart';
import '../core/web_login_ua.dart';
import '../core/web_page.dart';
import '../core/web_share_resolver.dart';
import 'login_confirm.dart';

/// 地区平台登录页（通用框架）：在平台官方页面用自己的
/// 账号登录一次，登录态只留在 WebView 会话里（App 不
/// 读取、不导出、不保存 Cookie）；游客解析优先，被登录
/// 墙拦下才借这个会话在页面内重试。付费/会员/DRM/地区
/// 限制不因登录绕过。
///
/// Android 原生可见 WebView
/// （与隐藏解析桥共用会话），Windows 内嵌 WebView2
/// （与隐藏解析共用环境）。返回 true 表示登录完成。
class PlatformLoginPage extends StatefulWidget {
  const PlatformLoginPage({super.key, required this.spec});

  final PlatformLoginSpec spec;

  /// 弹说明 → 打开官方页登录 → 成功则落本机标记。
  static Future<bool> show(BuildContext context, PlatformLoginSpec spec,
      {bool explain = true}) async {
    if (explain) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.tr('登录{p}（自己的账号）', {'p': S.tr(spec.displayName)})),
          content: Text(S.tr(
            '请用你自己的账号在{p}官方页面登录一次。登录态只留在这台设备的浏览器会话里，App 不读取、不导出、不保存你的 Cookie；游客解析优先，只在被登录墙拦下时才借登录态在页面内重试。{n}。{w}',
            {
              'p': S.tr(spec.displayName),
              'n': S.tr(spec.note),
              'w': S.tr(googleLoginWarning),
            },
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
    final bool ok;
    if (Platform.isWindows) {
      ok = await Navigator.of(context).push<bool>(
            MaterialPageRoute(builder: (_) => PlatformLoginPage(spec: spec)),
          ) ??
          false;
    } else {
      // Android 可见登录页用 Firefox UA（保留原形态，
      // Facebook/Naver/Kakao/LINE 等非 Google OAuth 弹窗
      // 沿用已验证的页面形态）；Google 登录在 App 内会被
      // 拦截，说明弹窗已明确请用平台自有账号。Windows
      // WebView2 仍用桌面 Chrome UA（见 _init）。
      ok = await openWebLoginPage(spec.loginUrl, androidWebLoginUa);
    }
    if (ok) await PlatformLoginState.setLoggedIn(spec.id, true);
    return ok;
  }

  @override
  State<PlatformLoginPage> createState() => _PlatformLoginPageState();
}

class _PlatformLoginPageState extends State<PlatformLoginPage> {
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
      await _controller.setUserAgent(WebShareResolver.desktopUa);
      await _controller.loadUrl(widget.spec.loginUrl);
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
        title: Text(
            S.tr('登录{p}（自己的账号）', {'p': S.tr(widget.spec.displayName)})),
        actions: [
          TextButton(
            // 弱校验：误点不直接落标记（见 login_confirm.dart）。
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
              S.tr('在官方页面登录后，点右上角「登录完成」'),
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
