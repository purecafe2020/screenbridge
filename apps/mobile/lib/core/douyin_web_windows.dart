import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:webview_windows/webview_windows.dart';

import 'douyin_resolver.dart';

/// 只读探针：序列化页面自身数据（全局变量/<video>/已加载资源），
/// 不改页面行为、不读 Cookie。Android 桥 DouyinWebBridge.kt 里有
/// 同一份 JS，两边改动必须同步。
const douyinProbeJs = r'''
(function(){function cap(s,n){return s&&s.length>n?s.slice(0,n):(s||'');}
function g(name){try{var v=window[name];if(v==null)return '';
return cap(typeof v==='string'?v:JSON.stringify(v),600000);}catch(e){return '';}}
var html=document.documentElement?document.documentElement.outerHTML:'';
var v=document.querySelector('video');
var vs=v?(v.currentSrc||v.src||''):'';
var res=[];try{var es=performance.getEntriesByType('resource');
for(var i=0;i<es.length;i++){var n=es[i].name;
if(n.indexOf('douyinvod')>=0||n.indexOf('bytecdn')>=0||
n.indexOf('/aweme/v1/play')>=0)res.push(n);}}catch(e){}
var globals={_ROUTER_DATA:g('_ROUTER_DATA'),RENDER_DATA:g('RENDER_DATA'),
__UNIVERSAL_DATA_FOR_REHYDRATION__:g('__UNIVERSAL_DATA_FOR_REHYDRATION__')};
var playable=!!vs||html.indexOf('"play_addr"')>=0||
(globals._ROUTER_DATA+globals.RENDER_DATA+
globals.__UNIVERSAL_DATA_FOR_REHYDRATION__).indexOf('play_addr')>=0;
return JSON.stringify({href:location.href,title:document.title||'',
html:cap(html,1500000),videoSrc:vs,globals:globals,
resources:res.slice(0,30),playable:playable});})()
''';

/// Windows 端抖音分享页加载（WebView2，与 Android DouyinWebBridge 同契约）。
///
/// 只做一件事：用隐藏的 WebView2 打开用户粘贴的分享链接，让页面
/// 自己的 JS 正常运行，轮询只读探针：可播放数据出现即回传；
/// 壳页稳定无数据（约 9 秒）也回传，由 Dart 侧换策略重试；
/// 硬超时回传最后一版。不伪造签名、不改页面、不读取/导出 Cookie；
/// 控制器用完即销毁。
///
/// WebView2 运行时缺失时抛 PlatformException(code: WEBVIEW2_MISSING)，
/// 由调用方转成如实的用户提示，绝不崩溃、也不静默改走后端。
class DouyinWebWindows {
  DouyinWebWindows._();

  /// 同一时刻只跑一个解析（与 Android 桥一致）：后到请求排队。
  static Future<void> _queue = Future<void>.value();

  static Future<DouyinPageData> fetchPage(
      String url, String userAgent, Duration timeout) {
    final run = _queue.then((_) => _fetch(url, userAgent, timeout));
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  static Future<DouyinPageData> _fetch(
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
      var page = const DouyinPageData();
      while (true) {
        var playable = false;
        try {
          final raw = await controller.executeScript(douyinProbeJs);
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
  static (DouyinPageData, bool)? _pageFromScriptResult(dynamic raw) {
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
      return (DouyinPageData.fromMap(map), obj['playable'] == true);
    }
    return null;
  }
}
