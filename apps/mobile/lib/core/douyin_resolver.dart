import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'douyin_web_windows.dart';
import 'hls_recorder.dart';
import 'l10n.dart';
import 'stream_resolver.dart';

/// 抖音解析器：App 内 WebView 打开用户粘贴的分享链接，页面自己的
/// JS 正常运行（签名由页面自己算），我们只从渲染后的页面数据里
/// 提取页面已暴露的播放地址。
///
/// 为什么不用服务端解析：抖音 Web 接口要求浏览器实时计算 a_bogus
/// 签名，服务端模拟签名已被风控封死（2026-12-12 实测）。
///
/// 合规底线（与 docs/parsing-compliance.md 对应，代码层面强制）：
/// - 只打开用户主动粘贴的单个分享链接，不批量、不爬取；
/// - 不伪造签名、不注入脚本改页面、不导出/读取 Cookie；
/// - 页面给什么播放地址就用什么：不做 playwm→play 之类的去水印
///   字符串手术；只有带水印地址时如实返回带水印的；
/// - 登录墙、私密/已删除视频提取不到就如实报错，不绕过。
class DouyinResolver implements StreamResolver {
  const DouyinResolver();

  static const _channel = MethodChannel('screenbridge/douyin_web');

  static const douyinPlaybackHeaders = <String, String>{
    'Referer': 'https://www.douyin.com/',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/120.0.6099.230 Mobile Safari/537.36',
  };

  @override
  String get label => S.tr('抖音');

  @override
  String get inputHint => S.tr('贴抖音分享链接');

  @override
  bool canHandle(String url) {
    // Android 走系统 WebView 桥，Windows 走 WebView2 隐藏加载；
    // 其他平台交回解析服务/引导，不在这里认领后假装能解。
    if (!douyinResolverSupported(
        isAndroid: Platform.isAndroid, isWindows: Platform.isWindows)) {
      return false;
    }
    return isDouyinShareUrl(url);
  }

  @override
  Future<ResolvedStream> resolve(String url) async {
    final target = url.trim();
    final String html;
    try {
      html = await _fetchPageHtml(target);
    } on PlatformException catch (e) {
      if (isWebView2MissingCode(e.code)) {
        throw StreamSourceException(S.tr(
          '这台 Windows 电脑没有安装 WebView2 运行时，无法在 App 内解析抖音链接。请安装微软 WebView2 Runtime 后重试；也可以在抖音里复制直链后粘贴播放。',
        ));
      }
      throw StreamSourceException(S.tr(
        '抖音页面加载失败（{e}）。请检查网络后重试；也可以在抖音里复制直链后粘贴播放。',
        {'e': e.message ?? e.code},
      ));
    } catch (e) {
      throw StreamSourceException(S.tr(
        '抖音页面加载超时。请检查网络后重试；也可以在抖音里复制直链后粘贴播放。',
      ));
    }
    final extracted = extractDouyinVideo(html);
    if (extracted != null) {
      return ResolvedStream(
        channels: [
          StreamChannel(
            name: extracted.title.isNotEmpty ? extracted.title : S.tr('抖音视频'),
            url: extracted.url,
            group: S.tr('抖音'),
            headers: douyinPlaybackHeaders,
          ),
        ],
        sourceUrl: target,
      );
    }
    // 提取不到：区分原因如实报错，不猜测、不假装支持。
    switch (classifyDouyinPage(html)) {
      case DouyinPageKind.loginWall:
        throw StreamSourceException(S.tr(
          '这个抖音视频需要登录才能看，App 内解析拿不到播放地址。可以先在抖音 App 里打开确认能播，再复制直链粘贴到这里。',
        ));
      case DouyinPageKind.unavailable:
        throw StreamSourceException(S.tr(
          '这个抖音视频可能已被删除或设为私密，页面里没有可播放地址。',
        ));
      case DouyinPageKind.unknown:
        throw StreamSourceException(S.tr(
          '没能从抖音页面里提取到播放地址（页面结构可能已变化）。可以稍后重试，或在抖音里复制直链后粘贴播放。',
        ));
    }
  }
}

/// 按平台取分享页 HTML：Android 走原生 WebView 桥（MethodChannel），
/// Windows 走 WebView2 隐藏加载。两边契约一致：轮询到页面数据出现
/// 或硬超时后回传渲染后 HTML。
Future<String> _fetchPageHtml(String target) async {
  if (Platform.isWindows) {
    return DouyinWebWindows.fetchPageHtml(
        target, const Duration(seconds: 25));
  }
  final page = await DouyinResolver._channel
      .invokeMapMethod<dynamic, dynamic>(
        'fetchPage',
        {'url': target, 'timeoutMs': 25000},
      )
      .timeout(const Duration(seconds: 35));
  return (page?['html'] as String?) ?? '';
}

/// 抖音 App 内解析支持的平台（纯函数，可单测）。
bool douyinResolverSupported(
        {required bool isAndroid, required bool isWindows}) =>
    isAndroid || isWindows;

/// WebView2 运行时缺失的错误码判定（纯函数，可单测）。
bool isWebView2MissingCode(String? code) => code == 'WEBVIEW2_MISSING';

/// 是否抖音分享链接（不含 TikTok——TikTok 维持走解析服务，不扩大范围）。
bool isDouyinShareUrl(String url) {
  final u = url.toLowerCase();
  return u.contains('v.douyin.com') ||
      u.contains('douyin.com/video/') ||
      u.contains('douyin.com/note/') ||
      u.contains('iesdouyin.com/share/');
}

class DouyinVideo {
  const DouyinVideo({required this.url, this.title = ''});
  final String url;
  final String title;
}

enum DouyinPageKind { loginWall, unavailable, unknown }

/// 页面分类（纯函数）：提取失败时给诚实原因。
DouyinPageKind classifyDouyinPage(String html) {
  if (html.isEmpty) return DouyinPageKind.unknown;
  if (html.contains('视频不存在') ||
      html.contains('作品不存在') ||
      html.contains('已删除') ||
      html.contains('"item_list":[]') ||
      html.contains('"item_list": []')) {
    return DouyinPageKind.unavailable;
  }
  if ((html.contains('登录') || html.contains('passport')) &&
      !html.contains('play_addr')) {
    return DouyinPageKind.loginWall;
  }
  return DouyinPageKind.unknown;
}

/// 从抖音分享页 HTML 里提取播放地址（纯函数，可单测）。
///
/// 容忍多种页面结构，依次尝试：
/// 1. `window._ROUTER_DATA = {...}` 内嵌 JSON（移动分享页主流）；
/// 2. `<script id="RENDER_DATA">` URL 编码 JSON（桌面页）；
/// 3. 全文正则兜底找 play_addr 的 url_list。
///
/// JSON 内优先 bit_rate 里码率最高的一档，其次 video.play_addr。
/// 地址原样返回（仅做 \u002F 等 JSON 转义还原），不改写路径。
DouyinVideo? extractDouyinVideo(String html) {
  if (html.isEmpty) return null;
  for (final jsonText in _embeddedJsonCandidates(html)) {
    try {
      final obj = jsonDecode(jsonText);
      final found = _findVideoInJson(obj);
      if (found != null) return found;
    } catch (_) {
      // 单个候选解析失败不影响后续兜底
    }
  }
  return _extractByRegex(html);
}

Iterable<String> _embeddedJsonCandidates(String html) sync* {
  // _ROUTER_DATA = { ... }（平衡括号截取，字符串内的括号不计数）
  final routerIdx = html.indexOf('_ROUTER_DATA');
  if (routerIdx >= 0) {
    final start = html.indexOf('{', routerIdx);
    if (start >= 0) {
      final end = _balancedJsonEnd(html, start);
      if (end > start) yield html.substring(start, end);
    }
  }
  // RENDER_DATA：<script id="RENDER_DATA" type="application/json">%7B...%7D</script>
  final renderMatch = RegExp(
    r'id="RENDER_DATA"[^>]*>([^<]+)</script>',
  ).firstMatch(html);
  if (renderMatch != null) {
    final raw = renderMatch.group(1)!.trim();
    try {
      yield Uri.decodeComponent(raw);
    } catch (_) {
      yield raw;
    }
  }
  // __UNIVERSAL_DATA_FOR_REHYDRATION__ 同为 script JSON
  final uniMatch = RegExp(
    r'id="__UNIVERSAL_DATA_FOR_REHYDRATION__"[^>]*>([^<]+)</script>',
  ).firstMatch(html);
  if (uniMatch != null) yield uniMatch.group(1)!.trim();
}

/// 从 start 处的 '{' 起找平衡的 '}' 之后的位置；找不到返回 -1。
int _balancedJsonEnd(String s, int start) {
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (var i = start; i < s.length; i++) {
    final c = s[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (c == r'\') {
        escaped = true;
      } else if (c == '"') {
        inString = false;
      }
      continue;
    }
    if (c == '"') {
      inString = true;
    } else if (c == '{') {
      depth++;
    } else if (c == '}') {
      depth--;
      if (depth == 0) return i + 1;
    }
  }
  return -1;
}

/// 在任意嵌套 JSON 里找视频对象：含 video.play_addr.url_list 的节点。
/// 优先 bit_rate 最高档；标题取同级 desc。
DouyinVideo? _findVideoInJson(dynamic node) {
  if (node is Map) {
    final video = node['video'];
    if (video is Map) {
      final url = _bestPlayUrl(video);
      if (url != null) {
        final desc = node['desc'];
        return DouyinVideo(
          url: url,
          title: desc is String ? desc.trim() : '',
        );
      }
    }
    for (final v in node.values) {
      final found = _findVideoInJson(v);
      if (found != null) return found;
    }
  } else if (node is List) {
    for (final v in node) {
      final found = _findVideoInJson(v);
      if (found != null) return found;
    }
  }
  return null;
}

String? _bestPlayUrl(Map<dynamic, dynamic> video) {
  // bit_rate 多档：取码率最高档的 play_addr
  final bitRate = video['bit_rate'];
  if (bitRate is List && bitRate.isNotEmpty) {
    Map<dynamic, dynamic>? best;
    var bestRate = -1;
    for (final entry in bitRate) {
      if (entry is Map) {
        final rate = entry['bit_rate'];
        final r = rate is num ? rate.toInt() : 0;
        if (r > bestRate && _firstUrl(entry['play_addr']) != null) {
          bestRate = r;
          best = entry;
        }
      }
    }
    final url = _firstUrl(best?['play_addr']);
    if (url != null) return url;
  }
  return _firstUrl(video['play_addr']);
}

String? _firstUrl(dynamic playAddr) {
  if (playAddr is Map) {
    final list = playAddr['url_list'];
    if (list is List) {
      for (final u in list) {
        if (u is String && u.startsWith('http')) return _unescapeUrl(u);
      }
    }
  }
  return null;
}

/// 还原 JSON/HTML 转义（只还原编码，不改写地址本身）。
String _unescapeUrl(String u) => u
    .replaceAll(r'\u002F', '/')
    .replaceAll(r'\u002f', '/')
    .replaceAll(r'\u0026', '&')
    .replaceAll(r'\/', '/')
    .replaceAll('&amp;', '&');

/// 正则兜底：直接找 play_addr 后的第一个 http 地址。
DouyinVideo? _extractByRegex(String html) {
  final m = RegExp(
    r'"play_addr"\s*:\s*\{[^}]*"url_list"\s*:\s*\[\s*"([^"]+)"',
  ).firstMatch(html);
  if (m == null) return null;
  final url = _unescapeUrl(m.group(1)!);
  if (!url.startsWith('http')) return null;
  return DouyinVideo(url: url);
}
