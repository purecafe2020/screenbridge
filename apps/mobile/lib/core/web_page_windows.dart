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
      // 隐藏解析不许页面弹窗（广告/登录墙弹窗会变成可见
      // 窗口打扰用户）；登录页才放行 OAuth 弹窗。
      await controller
          .setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);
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

  /// 在页面上下文执行 JS 取回字符串（与 Android 桥 evalOnPage
  /// 同契约）：表达式可返回 string 或 Promise<string>，结果存
  /// window.__sbEval 后轮询。视频号解析在元宝页面里以用户自己
  /// 的登录态调元宝解析接口时用；Cookie 不出 WebView 会话。
  static Future<String> evalOnPage(String url, String userAgent,
      String jsExpression, Duration timeout) {
    final run = _queue.then((_) => _eval(url, userAgent, jsExpression, timeout));
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  static Future<String> _eval(String url, String userAgent,
      String jsExpression, Duration timeout) async {
    final version = await WebviewController.getWebViewVersion();
    if (version == null) {
      throw PlatformException(
        code: 'WEBVIEW2_MISSING',
        message: 'WebView2 Runtime is not installed',
      );
    }
    final controller = WebviewController();
    try {
      await controller.initialize();
      await controller
          .setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);
      await controller.setUserAgent(userAgent);
      await controller.loadUrl(url);
      final deadline = DateTime.now().add(timeout);
      // 等页面就绪（document.readyState 交互/完成）再注入表达式，
      // 跳转中执行会丢上下文。
      var started = false;
      while (true) {
        try {
          if (!started) {
            final state = await controller
                .executeScript('document.readyState');
            if (state == 'interactive' || state == 'complete') {
              await controller.executeScript(
                  'window.__sbEval={done:false,text:"",error:""};'
                  'Promise.resolve().then(function(){return ($jsExpression);})'
                  '.then(function(v){window.__sbEval={done:true,'
                  'text:String(v==null?"":v),error:""};})'
                  '.catch(function(e){window.__sbEval={done:true,text:"",'
                  'error:String(e&&e.message?e.message:e)};});'
                  '"started"');
              started = true;
            }
          } else {
            final raw = await controller.executeScript(
                'JSON.stringify(window.__sbEval||null)');
            dynamic obj = raw;
            if (obj is String && obj.isNotEmpty && obj != 'null') {
              try {
                obj = jsonDecode(obj);
              } catch (_) {
                obj = null;
              }
            }
            if (obj is Map && obj['done'] == true) {
              final err = '${obj['error'] ?? ''}';
              if (err.isNotEmpty) {
                throw PlatformException(code: 'EVAL_FAILED', message: err);
              }
              return '${obj['text'] ?? ''}';
            }
          }
        } on PlatformException {
          rethrow;
        } catch (_) {
          // 跳转中执行失败，下一轮再试。
        }
        if (DateTime.now().isAfter(deadline)) {
          throw PlatformException(
              code: 'EVAL_TIMEOUT', message: 'page eval timed out');
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } finally {
      try {
        await controller.dispose();
      } catch (_) {}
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
