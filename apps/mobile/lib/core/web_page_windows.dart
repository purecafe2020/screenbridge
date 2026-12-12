import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:webview_windows/webview_windows.dart';

import 'web_page.dart';

/// Windows 端分享页加载（WebView2，与 Android WebView 桥同契约）。
///
/// 只做一件事：用隐藏的 WebView2 打开用户粘贴的分享链接，让页面
/// 自己的 JS 正常运行，轮询只读探针：可播放数据出现即回传；
/// 壳页稳定无数据（约 9 秒）也回传，由 Dart 侧换策略重试；
/// 硬超时回传最后一版。不伪造签名、不改页面、不读取/导出 Cookie；
/// 控制器用完即销毁。
///
/// WebView2 运行时缺失时抛 PlatformException(code: WEBVIEW2_MISSING)，
/// 由调用方转成如实的用户提示，绝不崩溃、也不静默改走后端。
class WebPageWindows {
  WebPageWindows._();

  /// 同一时刻只跑一个解析（与 Android 桥一致）：后到请求排队。
  static Future<void> _queue = Future<void>.value();

  static Future<WebPageData> fetchPage(
      String url, String userAgent, Duration timeout) {
    final run = _queue.then((_) => _fetch(url, userAgent, timeout));
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  static Future<WebPageData> _fetch(
      String url, String userAgent, Duration timeout) async {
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
      await controller.setUserAgent(userAgent);
      await controller.loadUrl(url);

      final deadline = DateTime.now().add(timeout);
      final started = DateTime.now();
      var page = const WebPageData();
      while (true) {
        var playable = false;
        try {
          final raw = await controller.executeScript(webPageProbeJs);
          final parsed = _pageFromScriptResult(raw);
          if (parsed != null) {
            page = parsed.$1;
            playable = parsed.$2;
          }
        } catch (_) {
          // 页面跳转中执行脚本可能失败，下一轮再试。
        }
        if (playable) break;
        final now = DateTime.now();
        // 壳页早退：页面已渲染但迟迟无可播放数据，交回 Dart 换策略，
        // 不把整个超时耗在一种页面形态上。
        if (page.html.isNotEmpty &&
            now.difference(started) > const Duration(seconds: 9)) {
          break;
        }
        if (now.isAfter(deadline)) {
          if (page.html.isEmpty && loadError.isNotEmpty) {
            throw PlatformException(code: 'LOAD_FAILED', message: loadError);
          }
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
      return page;
    } finally {
      await errorSub.cancel();
      try {
        await controller.dispose();
      } catch (_) {
        // initialize 失败时 dispose 可能抛错，忽略即可。
      }
    }
  }

  /// executeScript 返回值形态：JS 返回 JSON 字符串时插件已做一层
  /// jsonDecode，拿到 JSON 文本；个别路径也可能直接是 Map。
  static (WebPageData, bool)? _pageFromScriptResult(dynamic raw) {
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
      final map = <dynamic, dynamic>{
        'html': obj['html'],
        'finalUrl': obj['href'],
        'title': obj['title'],
        'videoSrc': obj['videoSrc'],
        'globals': obj['globals'],
        'resources': obj['resources'],
      };
      return (WebPageData.fromMap(map), obj['playable'] == true);
    }
    return null;
  }
}
