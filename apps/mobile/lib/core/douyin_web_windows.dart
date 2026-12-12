import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:webview_windows/webview_windows.dart';

/// Windows 端抖音分享页加载（WebView2，与 Android DouyinWebBridge 同契约）。
///
/// 只做一件事：用隐藏的 WebView2 打开用户粘贴的分享链接，让页面
/// 自己的 JS 正常运行，轮询到页面数据出现后回传渲染后 HTML，
/// 由 douyin_resolver.dart 提取页面已暴露的播放地址。
/// 不伪造签名、不注入脚本改页面、不读取/导出 Cookie；
/// 控制器用完即销毁。Cookie 只留在 WebView2 默认用户数据目录里
/// （用户自己登录过才有，我们不读取）。
///
/// WebView2 运行时缺失时抛 PlatformException(code: WEBVIEW2_MISSING)，
/// 由调用方转成如实的用户提示，绝不崩溃、也不静默改走后端。
class DouyinWebWindows {
  DouyinWebWindows._();

  static const _mobileUa =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.6099.230 Mobile Safari/537.36';
  static const _maxHtmlChars = 2000000;

  /// 同一时刻只跑一个解析（与 Android 桥一致）：后到请求排队等前一个
  /// 结束，避免两个隐藏 WebView 互相串话。
  static Future<void> _queue = Future<void>.value();

  static Future<String> fetchPageHtml(String url, Duration timeout) {
    final run = _queue.then((_) => _fetch(url, timeout));
    // 队列尾部吞掉错误，保证后续请求还能排上。
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  static Future<String> _fetch(String url, Duration timeout) async {
    final version = await WebviewController.getWebViewVersion();
    if (version == null) {
      throw PlatformException(
        code: 'WEBVIEW2_MISSING',
        message: 'WebView2 Runtime is not installed',
      );
    }

    final controller = WebviewController();
    var loadError = '';
    final errorSub = controller.onLoadError.listen((status) {
      loadError = status.name;
    });
    try {
      await controller.initialize();
      await controller.setUserAgent(_mobileUa);
      await controller.loadUrl(url);

      final deadline = DateTime.now().add(timeout);
      var html = '';
      while (true) {
        // 与 Android 桥相同的只读探针：仅读取渲染后 HTML，不改页面。
        try {
          final raw = await controller.executeScript(
            '(function(){var h=document.documentElement?'
            'document.documentElement.outerHTML:"";'
            'return JSON.stringify({href:location.href,html:h});})()',
          );
          html = _htmlFromScriptResult(raw) ?? html;
        } catch (_) {
          // 页面跳转中执行脚本可能失败，下一轮再试。
        }
        final hasData = html.contains('play_addr') ||
            html.contains('_ROUTER_DATA') ||
            html.contains('RENDER_DATA');
        if (hasData) break;
        if (DateTime.now().isAfter(deadline)) {
          if (html.isEmpty && loadError.isNotEmpty) {
            throw PlatformException(code: 'LOAD_FAILED', message: loadError);
          }
          break; // 回传最后一版 HTML，由 Dart 侧如实判定原因
        }
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
      return html.length > _maxHtmlChars
          ? html.substring(0, _maxHtmlChars)
          : html;
    } finally {
      await errorSub.cancel();
      try {
        await controller.dispose();
      } catch (_) {
        // initialize 失败时 dispose 可能抛错，忽略即可。
      }
    }
  }

  /// executeScript 的返回值形态：JS 返回 JSON 字符串时，插件已做一层
  /// jsonDecode，拿到的是 JSON 文本字符串；个别路径也可能直接是 Map。
  static String? _htmlFromScriptResult(dynamic raw) {
    dynamic obj = raw;
    if (obj is String) {
      if (obj.isEmpty || obj == 'null') return null;
      try {
        obj = jsonDecode(obj);
      } catch (_) {
        return null;
      }
    }
    if (obj is Map) {
      final html = obj['html'];
      if (html is String) return html;
    }
    return null;
  }
}
