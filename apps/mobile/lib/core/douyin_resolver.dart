import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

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
/// 页面形态（2026-12 调研）：移动 UA 落到 iesdouyin 分享页，数据在
/// window._ROUTER_DATA（videoInfoRes.item_list）；桌面 UA 落到
/// www.douyin.com/video 页，RENDER_DATA 只有应用配置，视频数据靠
/// 页面自己发 XHR 后渲染进 <video>。分享页还间歇性返回无
/// videoInfoRes 的瘦身壳页。因此解析按多策略重试：移动分享页 →
/// 桌面视频页 → 移动分享页（换 iesdouyin 直达），任一成功即停。
///
/// 合规底线（与 docs/parsing-compliance.md 对应，代码层面强制）：
/// - 只打开用户主动粘贴的单个分享链接，不批量、不爬取；
/// - 不伪造签名、不注入脚本改页面、不导出/读取 Cookie；
///   桥里只读评估页面自身数据（全局变量/<video>/资源列表）；
/// - 水印处理（产品决策）：优先页面暴露的无水印档位
///   （play_addr/bit_rate）；只有带水印地址时派生 play 变体，
///   且必须验证可达才用，验证失败回退原始带水印地址；
/// - 登录墙、验证码、私密/已删除视频提取不到就如实报错，不绕过。
class DouyinResolver implements StreamResolver {
  const DouyinResolver();

  static const _channel = MethodChannel('screenbridge/douyin_web');

  static const mobileUa =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.6099.230 Mobile Safari/537.36';
  static const desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.6099.230 Safari/537.36';

  static const douyinPlaybackHeaders = <String, String>{
    'Referer': 'https://www.douyin.com/',
    'User-Agent': mobileUa,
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
    final plan = douyinAttemptPlan(target, douyinVideoIdFromUrl(target));
    DouyinPageData? lastPage;
    Object? lastLoadError;
    var i = 0;
    while (i < plan.length) {
      final attempt = plan[i++];
      final DouyinPageData page;
      try {
        page = await _fetchPage(attempt);
      } on PlatformException catch (e) {
        if (isWebView2MissingCode(e.code)) {
          throw StreamSourceException(S.tr(
            '这台 Windows 电脑没有安装 WebView2 运行时，无法在 App 内解析抖音链接。请安装微软 WebView2 Runtime 后重试；也可以在抖音里复制直链后粘贴播放。',
          ));
        }
        lastLoadError = e;
        continue;
      } catch (e) {
        lastLoadError = e;
        continue;
      }
      lastPage = page;
      final video = extractDouyinVideoFromPage(page);
      if (video != null) {
        final chosen = await selectDouyinCandidate(
          video,
          (u) => _isReachable(u),
        );
        return ResolvedStream(
          channels: [
            StreamChannel(
              name: video.title.isNotEmpty
                  ? video.title
                  : (page.title.isNotEmpty ? page.title : S.tr('抖音视频')),
              url: chosen,
              group: S.tr('抖音'),
              headers: douyinPlaybackHeaders,
            ),
          ],
          sourceUrl: target,
        );
      }
      final kind = classifyDouyinPage(page.html, finalUrl: page.finalUrl);
      // 明确不可恢复的分类直接报错，不再重试激怒风控。
      if (kind == DouyinPageKind.unavailable ||
          kind == DouyinPageKind.captcha ||
          kind == DouyinPageKind.loginWall) {
        throw StreamSourceException(_failureMessage(kind, page));
      }
      // unknown / appDownload：可能是瘦身壳页或落错页面形态，
      // 用最终 URL 里拿到的视频 id 补齐后续策略再试。
      final id = douyinVideoIdFromUrl(page.finalUrl);
      if (id != null) {
        for (final extra in douyinAttemptPlan(target, id)) {
          if (!plan.any((a) => a.url == extra.url)) plan.add(extra);
        }
      }
    }
    if (lastPage != null) {
      final kind =
          classifyDouyinPage(lastPage.html, finalUrl: lastPage.finalUrl);
      throw StreamSourceException(_failureMessage(kind, lastPage));
    }
    if (lastLoadError is PlatformException) {
      final e = lastLoadError;
      throw StreamSourceException(S.tr(
        '抖音页面加载失败（{e}）。请检查网络后重试；也可以在抖音里复制直链后粘贴播放。',
        {'e': e.message ?? e.code},
      ));
    }
    throw StreamSourceException(S.tr(
      '抖音页面加载超时。请检查网络后重试；也可以在抖音里复制直链后粘贴播放。',
    ));
  }

  String _failureMessage(DouyinPageKind kind, DouyinPageData page) {
    final diag = DouyinDiagnostics.fromPage(page).format();
    final base = switch (kind) {
      DouyinPageKind.loginWall => S.tr(
          '这个抖音视频需要登录才能看，App 内解析拿不到播放地址。可以先在抖音 App 里打开确认能播，再复制直链粘贴到这里。',
        ),
      DouyinPageKind.unavailable => S.tr(
          '这个抖音视频可能已被删除或设为私密，页面里没有可播放地址。',
        ),
      DouyinPageKind.captcha => S.tr(
          '抖音对这次访问弹出了验证码，App 内解析被风控拦下。稍等一会儿再试，或先在抖音 App 里打开这个视频再回来贴链接。',
        ),
      DouyinPageKind.appDownload => S.tr(
          '抖音分享页只给了下载 App 的引导页，没有暴露播放地址。稍后重试，或在抖音里复制直链后粘贴播放。',
        ),
      DouyinPageKind.unknown => S.tr(
          '没能从抖音页面里提取到播放地址（页面结构可能已变化）。可以稍后重试，或在抖音里复制直链后粘贴播放。',
        ),
    };
    return '$base\n${S.tr('诊断：{d}', {'d': diag})}';
  }

  /// 派生无水印变体的可达性验证：HEAD 优先，405/403 时用
  /// Range 单字节 GET 兜底。只验证我们派生的地址，页面原样
  /// 暴露的地址不额外请求。
  Future<bool> _isReachable(String url) async {
    try {
      final head = await http
          .head(Uri.parse(url), headers: douyinPlaybackHeaders)
          .timeout(const Duration(seconds: 6));
      if (head.statusCode == 200 ||
          head.statusCode == 206 ||
          head.statusCode == 301 ||
          head.statusCode == 302) {
        return true;
      }
      if (head.statusCode != 405 && head.statusCode != 403) return false;
      final get = await http.get(Uri.parse(url), headers: {
        ...douyinPlaybackHeaders,
        'Range': 'bytes=0-0',
      }).timeout(const Duration(seconds: 6));
      return get.statusCode == 200 || get.statusCode == 206;
    } catch (_) {
      return false;
    }
  }
}

/// 一次解析尝试：目标 URL + UA 形态。
class DouyinAttempt {
  const DouyinAttempt(this.url, this.userAgent);
  final String url;
  final String userAgent;
}

/// 多策略尝试计划（纯函数）：移动分享页 → 桌面视频页 →
/// iesdouyin 分享页直达。已知视频 id 时才有后两步。
List<DouyinAttempt> douyinAttemptPlan(String originalUrl, String? videoId) {
  final plan = <DouyinAttempt>[
    DouyinAttempt(originalUrl, DouyinResolver.mobileUa),
  ];
  if (videoId != null && videoId.isNotEmpty) {
    final desktop = 'https://www.douyin.com/video/$videoId';
    final share = 'https://www.iesdouyin.com/share/video/$videoId/';
    if (desktop != originalUrl) {
      plan.add(DouyinAttempt(desktop, DouyinResolver.desktopUa));
    }
    if (share != originalUrl) {
      plan.add(DouyinAttempt(share, DouyinResolver.mobileUa));
    }
  }
  return plan;
}

/// 从 URL 里提取抖音视频数字 id（纯函数）。
String? douyinVideoIdFromUrl(String url) {
  final m = RegExp(r'/(?:video|note|share/video|share/note)/(\d{6,})')
      .firstMatch(url);
  return m?.group(1);
}

/// 桥回传的页面数据：渲染后 HTML + 只读探针拿到的页面自身数据。
class DouyinPageData {
  const DouyinPageData({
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

  /// 页面 <video> 元素的 currentSrc（桌面页 XHR 渲染后的播放地址）。
  final String videoSrc;

  /// window 全局变量序列化文本：_ROUTER_DATA / RENDER_DATA /
  /// __UNIVERSAL_DATA_FOR_REHYDRATION__（只读评估页面自身数据）。
  final Map<String, String> globals;

  /// 页面自己加载过的视频 CDN 资源 URL（performance 资源列表，
  /// 只读观察，不发任何请求）。
  final List<String> resources;

  factory DouyinPageData.fromMap(Map<dynamic, dynamic>? map) {
    if (map == null) return const DouyinPageData();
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
    return DouyinPageData(
      html: s('html'),
      finalUrl: s('finalUrl'),
      title: s('title'),
      videoSrc: s('videoSrc'),
      globals: globals,
      resources: resources,
    );
  }
}

/// 按平台取分享页数据：Android 走原生 WebView 桥（MethodChannel），
/// Windows 走 WebView2 隐藏加载。两边契约一致：轮询到可播放数据
/// 出现、壳页稳定无数据、或硬超时后回传。
Future<DouyinPageData> _fetchPage(DouyinAttempt attempt) async {
  if (Platform.isWindows) {
    return DouyinWebWindows.fetchPage(
      attempt.url,
      attempt.userAgent,
      const Duration(seconds: 20),
    );
  }
  final page = await DouyinResolver._channel
      .invokeMapMethod<dynamic, dynamic>(
        'fetchPage',
        {
          'url': attempt.url,
          'timeoutMs': 20000,
          'userAgent': attempt.userAgent,
        },
      )
      .timeout(const Duration(seconds: 30));
  return DouyinPageData.fromMap(page);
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
  const DouyinVideo({
    required this.candidates,
    required this.exposedUrls,
    this.title = '',
  });

  /// 按偏好排序的候选地址：页面暴露的无水印档位 → 验证后可用的
  /// 派生无水印变体 → 页面暴露的带水印地址 → download_addr。
  final List<String> candidates;

  /// 页面原样暴露的地址集合；不在其中的候选是我们派生的，
  /// 使用前必须验证可达。
  final Set<String> exposedUrls;
  final String title;

  String get url => candidates.first;
}

/// 是否带水印变体地址（playwm）。
bool isWatermarkedDouyinUrl(String url) =>
    url.contains('/playwm/') || url.contains('playwm?');

/// 由带水印地址派生无水印变体（playwm→play）；非带水印返回 null。
/// 派生地址必须经可达性验证才可使用，失败回退原地址。
String? deriveUnwatermarkedDouyinUrl(String url) {
  if (!isWatermarkedDouyinUrl(url)) return null;
  return url.replaceAll('/playwm/', '/play/').replaceAll('playwm?', 'play?');
}

/// 候选排序（纯函数）：primary 为 play_addr/bit_rate 档位
/// （通常无水印），download 为 download_addr（常带水印，垫底）。
/// 顺序：primary 无水印 → primary 派生 → primary 带水印 →
/// download 无水印 → download 派生 → download 带水印。
List<String> orderDouyinCandidates(
    List<String> primary, List<String> download) {
  final out = <String>[];
  void add(String? u) {
    if (u != null && u.isNotEmpty && !out.contains(u)) out.add(u);
  }

  for (final group in [primary, download]) {
    for (final u in group) {
      if (!isWatermarkedDouyinUrl(u)) add(u);
    }
    for (final u in group) {
      add(deriveUnwatermarkedDouyinUrl(u));
    }
    for (final u in group) {
      if (isWatermarkedDouyinUrl(u)) add(u);
    }
  }
  return out;
}

/// 选最终播放地址：页面暴露的地址直接用；派生地址先验证可达，
/// 不可达就跳过，最终回退到页面暴露的原始地址，播放永不因
/// 去水印尝试而中断。reachability 可注入以便单测。
Future<String> selectDouyinCandidate(
  DouyinVideo video,
  Future<bool> Function(String url) reachability,
) async {
  for (final candidate in video.candidates) {
    if (video.exposedUrls.contains(candidate)) return candidate;
    if (await reachability(candidate)) return candidate;
  }
  // 全部派生都不可达：回退第一个页面暴露地址（带水印也播）。
  for (final candidate in video.candidates) {
    if (video.exposedUrls.contains(candidate)) return candidate;
  }
  return video.candidates.first;
}

enum DouyinPageKind { loginWall, unavailable, captcha, appDownload, unknown }

/// 页面分类（纯函数）：提取失败时给诚实原因。
DouyinPageKind classifyDouyinPage(String html, {String finalUrl = ''}) {
  if (html.isEmpty) return DouyinPageKind.unknown;
  if (html.contains('视频不存在') ||
      html.contains('作品不存在') ||
      html.contains('已删除') ||
      finalUrl.contains('web_video_404') ||
      html.contains('"item_list":[]') ||
      html.contains('"item_list": []')) {
    return DouyinPageKind.unavailable;
  }
  if (html.contains('验证码') ||
      html.contains('滑块验证') ||
      html.contains('安全验证') ||
      html.contains('captcha') ||
      finalUrl.contains('verify')) {
    return DouyinPageKind.captcha;
  }
  if ((html.contains('打开抖音') ||
          html.contains('下载抖音') ||
          html.contains('立即打开') ||
          html.contains('打开APP') ||
          html.contains('打开 App')) &&
      !html.contains('play_addr')) {
    return DouyinPageKind.appDownload;
  }
  if ((html.contains('登录后观看') ||
          html.contains('请登录') ||
          html.contains('passport')) &&
      !html.contains('play_addr')) {
    return DouyinPageKind.loginWall;
  }
  return DouyinPageKind.unknown;
}

/// 失败诊断摘要：用户截图即可定位问题，不含 Cookie/签名等敏感信息。
class DouyinDiagnostics {
  const DouyinDiagnostics({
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

  factory DouyinDiagnostics.fromPage(DouyinPageData page) {
    final html = page.html;
    bool has(String s) =>
        html.contains(s) || page.globals.values.any((g) => g.contains(s));
    return DouyinDiagnostics(
      finalUrl: page.finalUrl,
      title: page.title,
      htmlLength: html.length,
      resourceCount: page.resources.length,
      markers: {
        'ROUTER': has('_ROUTER_DATA'),
        'RENDER': has('RENDER_DATA'),
        'UNI': has('__UNIVERSAL_DATA_FOR_REHYDRATION__'),
        'play_addr': has('play_addr'),
        'video': page.videoSrc.isNotEmpty || html.contains('<video'),
        'og:video': html.contains('og:video'),
        'slim': html.contains('"videoInfoRes":null') ||
            html.contains('"videoInfoRes": null') ||
            html.contains('"video_layout":null'),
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

/// 从完整页面数据提取播放地址（纯函数）：全局变量 JSON →
/// HTML 内嵌 JSON → <video> src → og:video meta → 页面已加载的
/// CDN 资源 → 正则兜底。
DouyinVideo? extractDouyinVideoFromPage(DouyinPageData page) {
  for (final text in page.globals.values) {
    final found = _extractFromJsonText(text);
    if (found != null) return found;
  }
  final fromHtml = extractDouyinVideo(page.html);
  if (fromHtml != null) return fromHtml;
  if (page.videoSrc.startsWith('http')) {
    return _singleCandidate(page.videoSrc);
  }
  final resource = pickDouyinResourceUrl(page.resources);
  if (resource != null) return _singleCandidate(resource);
  return null;
}

DouyinVideo _singleCandidate(String url) {
  final clean = _unescapeUrl(url);
  return DouyinVideo(
    candidates: orderDouyinCandidates([clean], const []),
    exposedUrls: {clean},
  );
}

/// 从页面已加载资源里挑视频 CDN 地址（纯函数）：只认视频域名，
/// 排除图片域名与图片扩展名。
String? pickDouyinResourceUrl(List<String> resources) {
  for (final r in resources) {
    final u = r.toLowerCase();
    if (!u.startsWith('http')) continue;
    if (u.contains('douyinpic') || u.contains('byteimg')) continue;
    if (u.contains('.jpg') ||
        u.contains('.png') ||
        u.contains('.webp') ||
        u.contains('.gif')) {
      continue;
    }
    if (u.contains('douyinvod.com') ||
        u.contains('bytecdn') ||
        u.contains('/aweme/v1/play')) {
      return r;
    }
  }
  return null;
}

/// 从抖音分享页 HTML 里提取播放地址（纯函数，可单测）。
///
/// 依次尝试：_ROUTER_DATA 内嵌 JSON、RENDER_DATA、
/// __UNIVERSAL_DATA_FOR_REHYDRATION__、og:video/twitter meta、
/// <video src>、正则兜底（play_addr / play_addr_h264 /
/// download_addr）。
DouyinVideo? extractDouyinVideo(String html) {
  if (html.isEmpty) return null;
  for (final jsonText in _embeddedJsonCandidates(html)) {
    final found = _extractFromJsonText(jsonText);
    if (found != null) return found;
  }
  final meta = _extractMetaVideo(html);
  if (meta != null) return meta;
  final tag = _extractVideoTag(html);
  if (tag != null) return tag;
  return _extractByRegex(html);
}

DouyinVideo? _extractFromJsonText(String text) {
  try {
    return _findVideoInJson(jsonDecode(text));
  } catch (_) {
    return null;
  }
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

/// 在任意嵌套 JSON 里找视频对象：含 video.play_addr.url_list 的节点
/// （含 aweme_detail 包装，靠递归覆盖）。候选收集顺序：
/// bit_rate 高档在前，其次 play_addr / play_addr_h264；
/// download_addr 单独垫底。标题取同级 desc。
DouyinVideo? _findVideoInJson(dynamic node) {
  if (node is Map) {
    final video = node['video'];
    if (video is Map) {
      final primary = <String>[];
      final bitRate = video['bit_rate'];
      if (bitRate is List) {
        final entries = bitRate.whereType<Map>().toList()
          ..sort((a, b) {
            final ra = a['bit_rate'] is num ? (a['bit_rate'] as num) : 0;
            final rb = b['bit_rate'] is num ? (b['bit_rate'] as num) : 0;
            return rb.compareTo(ra);
          });
        for (final entry in entries) {
          _collectUrls(entry['play_addr'], primary);
          _collectUrls(entry['play_addr_h264'], primary);
        }
      }
      _collectUrls(video['play_addr'], primary);
      _collectUrls(video['play_addr_h264'], primary);
      final download = <String>[];
      _collectUrls(video['download_addr'], download);
      if (primary.isNotEmpty || download.isNotEmpty) {
        final desc = node['desc'];
        return DouyinVideo(
          candidates: orderDouyinCandidates(primary, download),
          exposedUrls: {...primary, ...download},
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

void _collectUrls(dynamic addr, List<String> out) {
  if (addr is Map) {
    final list = addr['url_list'];
    if (list is List) {
      for (final u in list) {
        if (u is String && u.startsWith('http')) {
          final clean = _unescapeUrl(u);
          if (!out.contains(clean)) out.add(clean);
        }
      }
    }
  }
}

/// 还原 JSON/HTML 转义（只还原编码，不改写地址本身）。
String _unescapeUrl(String u) => u
    .replaceAll(r'\u002F', '/')
    .replaceAll(r'\u002f', '/')
    .replaceAll(r'\u0026', '&')
    .replaceAll(r'\/', '/')
    .replaceAll('&amp;', '&');

/// og:video / twitter:player:stream meta 兜底。
DouyinVideo? _extractMetaVideo(String html) {
  for (final key in ['og:video:url', 'og:video', 'twitter:player:stream']) {
    final m = RegExp(
      '<meta[^>]+(?:property|name)="$key"[^>]+content="([^"]+)"',
    ).firstMatch(html);
    if (m != null) {
      final url = _unescapeUrl(m.group(1)!);
      if (url.startsWith('http')) return _singleCandidate(url);
    }
    final reversed = RegExp(
      '<meta[^>]+content="([^"]+)"[^>]+(?:property|name)="$key"',
    ).firstMatch(html);
    if (reversed != null) {
      final url = _unescapeUrl(reversed.group(1)!);
      if (url.startsWith('http')) return _singleCandidate(url);
    }
  }
  return null;
}

/// <video src="..."> 兜底（blob: 地址不可用，跳过）。
DouyinVideo? _extractVideoTag(String html) {
  final m = RegExp(r'<video[^>]+src="([^"]+)"').firstMatch(html);
  if (m == null) return null;
  final url = _unescapeUrl(m.group(1)!);
  if (!url.startsWith('http')) return null;
  return _singleCandidate(url);
}

/// 正则兜底：依次找 play_addr / play_addr_h264 / download_addr
/// 后的第一个 http 地址（download 垫底，与 JSON 路径一致）。
DouyinVideo? _extractByRegex(String html) {
  for (final key in ['play_addr', 'play_addr_h264', 'download_addr']) {
    final m = RegExp(
      '"$key"\\s*:\\s*\\{[^}]*"url_list"\\s*:\\s*\\[\\s*"([^"]+)"',
    ).firstMatch(html);
    if (m == null) continue;
    final url = _unescapeUrl(m.group(1)!);
    if (!url.startsWith('http')) continue;
    if (key == 'download_addr') {
      return DouyinVideo(
        candidates: orderDouyinCandidates(const [], [url]),
        exposedUrls: {url},
      );
    }
    return _singleCandidate(url);
  }
  return null;
}
