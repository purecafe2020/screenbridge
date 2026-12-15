import 'dart:io';

import 'package:flutter/services.dart';

import 'web_page_windows.dart';

/// 通用分享页加载：隐藏 WebView 打开用户粘贴的分享链接，页面自己
/// 的 JS 正常运行（签名/渲染都由页面自己完成），我们只读回页面
/// 自身数据交 Dart 侧提取播放地址。抖音解析与通用平台解析共用
/// 这一层（Android 系统 WebView 桥 / Windows WebView2）。
///
/// 合规底线：只打开用户主动粘贴的单个链接；不伪造签名、不注入
/// 脚本改页面行为、不读取/导出 Cookie；探针只读评估全局变量 /
/// <video> / 已加载资源列表。Cookie 只留在 WebView 默认会话里
/// （用户自己登录过才有，我们不读取、不落盘）。

/// 只读探针：序列化页面自身数据。Android 桥 DouyinWebBridge.kt
/// 里有同一份 JS，两边改动必须同步。
const webPageProbeJs = r'''
(function(){function cap(s,n){return s&&s.length>n?s.slice(0,n):(s||'');}
function g(name){try{var v=window[name];if(v==null)return '';
return cap(typeof v==='string'?v:JSON.stringify(v),600000);}catch(e){return '';}}
var html=document.documentElement?document.documentElement.outerHTML:'';
var vs='';try{var vids=document.querySelectorAll('video');
for(var i=0;i<vids.length;i++){var s=vids[i].currentSrc||vids[i].src||'';
if(s.indexOf('http')===0){vs=s;break;}if(!vs)vs=s;}}catch(e){}
var res=[];try{var es=performance.getEntriesByType('resource');
for(var i=0;i<es.length;i++){var n=es[i].name;var l=n.toLowerCase();
if(l.indexOf('.mp4')>=0||l.indexOf('.m3u8')>=0||
l.indexOf('douyinvod')>=0||l.indexOf('bytecdn')>=0||
l.indexOf('/aweme/v1/play')>=0||l.indexOf('video.twimg.com')>=0||
l.indexOf('v.redd.it')>=0)res.push(n);}}catch(e){}
var globals={_ROUTER_DATA:g('_ROUTER_DATA'),RENDER_DATA:g('RENDER_DATA'),
__UNIVERSAL_DATA_FOR_REHYDRATION__:g('__UNIVERSAL_DATA_FOR_REHYDRATION__'),
__INITIAL_STATE__:g('__INITIAL_STATE__'),__NEXT_DATA__:g('__NEXT_DATA__')};
var all=html;for(var k in globals)all+=globals[k];
var playable=(vs.indexOf('http')===0)||res.length>0||
all.indexOf('"play_addr"')>=0||all.indexOf('og:video')>=0;
return JSON.stringify({href:location.href,title:document.title||'',
html:cap(html,1500000),videoSrc:vs,globals:globals,
resources:res.slice(0,30),playable:playable});})()
''';

/// 桥回传的页面数据：渲染后 HTML + 只读探针拿到的页面自身数据。
class WebPageData {
  const WebPageData({
    this.html = '',
    this.finalUrl = '',
    this.title = '',
    this.videoSrc = '',
    this.globals = const {},
    this.resources = const [],
  });

  final String html;
  final String finalUrl;
  final String title;

  /// 页面 <video> 元素的 currentSrc（XHR 渲染后的播放地址）。
  final String videoSrc;

  /// window 全局变量序列化文本（只读评估页面自身数据）。
  final Map<String, String> globals;

  /// 页面自己加载过的视频资源 URL（performance 资源列表，
  /// 只读观察，不发任何请求）。
  final List<String> resources;

  factory WebPageData.fromMap(Map<dynamic, dynamic>? map) {
    if (map == null) return const WebPageData();
    final globals = <String, String>{};
    final rawGlobals = map['globals'];
    if (rawGlobals is Map) {
      rawGlobals.forEach((k, v) {
        if (k is String && v is String && v.isNotEmpty) globals[k] = v;
      });
    }
    final resources = <String>[];
    final rawRes = map['resources'];
    if (rawRes is List) {
      for (final r in rawRes) {
        if (r is String && r.isNotEmpty) resources.add(r);
      }
    }
    String s(String key) => map[key] is String ? map[key] as String : '';
    return WebPageData(
      html: s('html'),
      finalUrl: s('finalUrl'),
      title: s('title'),
      videoSrc: s('videoSrc'),
      globals: globals,
      resources: resources,
    );
  }
}

/// App 内 WebView 解析支持的平台（纯函数，可单测）。
bool webViewResolverSupported(
        {required bool isAndroid, required bool isWindows}) =>
    isAndroid || isWindows;

const _channel = MethodChannel('screenbridge/douyin_web');

/// 按平台取分享页数据：Android 走原生 WebView 桥（MethodChannel），
/// Windows 走 WebView2 隐藏加载。两边契约一致：轮询到可播放数据
/// 出现、壳页稳定无数据、或硬超时后回传。
Future<WebPageData> fetchWebPage(
    String url, String userAgent, Duration timeout) async {
  if (Platform.isWindows) {
    return WebPageWindows.fetchPage(url, userAgent, timeout);
  }
  final page = await _channel.invokeMapMethod<dynamic, dynamic>(
    'fetchPage',
    {
      'url': url,
      'timeoutMs': timeout.inMilliseconds,
      'userAgent': userAgent,
    },
  ).timeout(timeout + const Duration(seconds: 10));
  return WebPageData.fromMap(page);
}

/// 在页面上下文里执行一段 JS 并取回字符串结果（视频号解析用：
/// 在腾讯元宝页面里以用户自己的登录态调元宝自己的解析接口，
/// Cookie 由 WebView 会话自动携带，我们不读取、不导出）。
///
/// [jsExpression] 须是返回 string 或 Promise<string> 的 JS 表达式。
/// 桥把结果存进 window.__sbEval 后轮询取回；超时/页面错误抛
/// PlatformException。只用于用户主动贴链接触发的单次解析，
/// 不注入改页面行为的脚本、不做批量请求。
Future<String> evalWebPage(
    String url, String userAgent, String jsExpression, Duration timeout) async {
  if (Platform.isWindows) {
    return WebPageWindows.evalOnPage(url, userAgent, jsExpression, timeout);
  }
  final result = await _channel.invokeMethod<String>(
    'evalOnPage',
    {
      'url': url,
      'timeoutMs': timeout.inMilliseconds,
      'userAgent': userAgent,
      'js': jsExpression,
    },
  ).timeout(timeout + const Duration(seconds: 10));
  return result ?? '';
}

/// 打开可见的登录页（Android 原生 Activity / Windows 由 UI 层
/// Webview 控件承载，见 yuanbao_login_page.dart）。用户在腾讯
/// 官方页面里用自己的账号登录，登录态只留在 WebView 会话里。
/// 返回 true 表示用户点「完成」关闭，false 表示取消。
Future<bool> openWebLoginPage(String url, String userAgent) async {
  if (Platform.isWindows) {
    throw PlatformException(
        code: 'USE_UI_LOGIN', message: 'Windows login uses UI Webview');
  }
  final ok = await _channel.invokeMethod<bool>(
    'openLoginPage',
    {'url': url, 'userAgent': userAgent},
  );
  return ok ?? false;
}

/// 打开官方登录页并回传该站 Cookie 头（自建零门槛）。
/// 仅 Android；用户点「登录完成」才回传，取消返回空串。
/// 调用方必须先经用户显式同意，且只发往用户自己的网关。
Future<String> openCookieLoginPage(String url, String userAgent) async {
  if (!Platform.isAndroid) return '';
  final cookie = await _channel.invokeMethod<String>(
    'openCookieLoginPage',
    {'url': url, 'userAgent': userAgent},
  );
  return cookie ?? '';
}

/// 失败诊断摘要：用户截图即可定位问题，不含 Cookie/签名等敏感信息。
class WebPageDiagnostics {
  const WebPageDiagnostics({
    required this.finalUrl,
    required this.title,
    required this.htmlLength,
    required this.markers,
    required this.resourceCount,
  });

  final String finalUrl;
  final String title;
  final int htmlLength;
  final Map<String, bool> markers;
  final int resourceCount;

  factory WebPageDiagnostics.fromPage(WebPageData page) {
    final html = page.html;
    bool has(String s) =>
        html.contains(s) || page.globals.values.any((g) => g.contains(s));
    return WebPageDiagnostics(
      finalUrl: page.finalUrl,
      title: page.title,
      htmlLength: html.length,
      resourceCount: page.resources.length,
      markers: {
        'og:video': html.contains('og:video'),
        'video': page.videoSrc.isNotEmpty || html.contains('<video'),
        'mp4': has('.mp4'),
        'm3u8': has('.m3u8'),
        'globals': page.globals.isNotEmpty,
      },
    );
  }

  String format() {
    final uri = Uri.tryParse(finalUrl);
    final where = uri == null || uri.host.isEmpty
        ? finalUrl
        : '${uri.host}${uri.path}';
    final marks =
        markers.entries.map((e) => '${e.key}${e.value ? '✓' : '✗'}').join(' ');
    final t = title.length > 24 ? '${title.substring(0, 24)}…' : title;
    return 'url=$where title=$t html=$htmlLength res=$resourceCount $marks';
  }
}
