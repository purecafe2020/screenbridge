import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'hls_recorder.dart';
import 'isaac64.dart';
import 'l10n.dart';
import 'stream_resolver.dart';
import 'web_page.dart';

/// 微信视频号解析器（App 内）：贴 sph 分享链接直接解析播放/下载。
///
/// 通路（2026-12 调研，协议事实）：
/// 1. 在腾讯元宝页面上下文里以用户自己的登录态调元宝解析接口
///    get_parse_result，sph 链接换 playable_url（token + eid）；
/// 2. 调视频号 finder-preview get_feed_info（带 Origin 头）拿
///    feedInfo.videoUrl（finder.video.qq.com）与 decodeKey；
/// 3. 文件前 128 KiB 被 ISAAC64 XOR 加密（decodeKey 为 0 时
///    未加密），本机解密代理边拉边解，播放器/下载都走代理，
///    拿到的是明文 MP4。
///
/// 合规底线（与 docs/parsing-compliance.md 对应）：
/// - 只用用户自己的元宝登录态（WebView 官方登录页，Cookie 不
///   读取、不导出、不发往腾讯以外任何地方）；不用第三方解析
///   服务（那些背后挂别人的账号）；
/// - 只解用户自己能看的公开内容；付费/会员/私密/已删除如实
///   拒绝，不绕过；
/// - 解密只用 feed 接口返回给已授权会话的 decodeKey，类同
///   HLS AES-128 密钥在播放列表里；
/// - 单链接手动触发，不批量、不爬取。
class WechatChannelsResolver implements StreamResolver {
  const WechatChannelsResolver();

  static const desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.6099.230 Safari/537.36';
  static const yuanbaoHome = 'https://yuanbao.tencent.com/';

  @override
  String get label => S.tr('视频号');

  @override
  String get inputHint => S.tr('贴微信视频号分享链接');

  @override
  bool canHandle(String url) {
    if (!webViewResolverSupported(
        isAndroid: Platform.isAndroid, isWindows: Platform.isWindows)) {
      return false;
    }
    return isWechatChannelsUrl(url);
  }

  @override
  Future<ResolvedStream> resolve(String url) async {
    await refreshEgressBeforeResolve();
    final shareUrl = normalizeWechatChannelsUrl(url.trim());
    // 第一步：元宝页面上下文调解析接口（带用户自己的登录态）。
    final String parseText;
    try {
      parseText = await evalWebPage(
        yuanbaoHome,
        desktopUa,
        yuanbaoParseJs(shareUrl),
        const Duration(seconds: 40),
      );
    } on PlatformException catch (e) {
      if (e.code == 'WEBVIEW2_MISSING') {
        throw StreamSourceException(S.tr(
          '这台 Windows 电脑没有安装 WebView2 运行时，无法在 App 内解析视频号链接。请安装微软 WebView2 Runtime 后重试；也可以在微信里用官方保存后贴直链播放。',
        ));
      }
      throw StreamSourceException(S.tr(
        '视频号解析失败：连不上腾讯元宝页面（{e}）。请检查网络后重试。',
        {'e': e.message ?? e.code},
      ));
    }
    final cred = parseYuanbaoParseResult(parseText);
    // 第二步：feed 接口拿视频地址与解密密钥（不带 Cookie，
    // 只带上一步换到的临时凭证）。
    final video = await _fetchFeedInfo(cred.token, cred.exportId);
    // 第三步：本机解密代理出明文 MP4（播放/下载共用）。
    final proxyUrl = await WxDecryptProxy.instance.register(
      upstreamUrl: video.videoUrl,
      decodeKey: video.decodeKey,
      headers: const {
        'Referer': 'https://channels.weixin.qq.com/',
        'User-Agent': desktopUa,
      },
    );
    return ResolvedStream(
      channels: [
        StreamChannel(
          name: video.title.isNotEmpty ? video.title : S.tr('视频号视频'),
          url: proxyUrl,
          group: S.tr('视频号'),
          logo: video.coverUrl,
        ),
      ],
      sourceUrl: shareUrl,
    );
  }

  Future<WxChannelsVideo> _fetchFeedInfo(String token, String exportId) async {
    final rid =
        '${(DateTime.now().millisecondsSinceEpoch ~/ 1000).toRadixString(16)}-'
        '${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';
    final api = Uri.parse(
        'https://channels.weixin.qq.com/finder-preview/api/feed/get_feed_info'
        '?_rid=$rid&_pageUrl='
        '${Uri.encodeComponent('https://channels.weixin.qq.com/finder-preview/pages/feed')}');
    final http.Response res;
    try {
      res = await http
          .post(
            api,
            headers: {
              'Content-Type': 'application/json',
              'Origin': 'https://channels.weixin.qq.com',
              'Referer': 'https://channels.weixin.qq.com/finder-preview/'
                  'pages/feed?token=${Uri.encodeComponent(token)}'
                  '&eid=${Uri.encodeComponent(exportId)}',
              'User-Agent': desktopUa,
            },
            body: jsonEncode({
              'baseReq': {'generalToken': token},
              'exportId': exportId,
            }),
          )
          .timeout(const Duration(seconds: 25));
    } catch (e) {
      throw StreamSourceException(S.tr(
        '视频号解析失败：连不上视频号接口（{e}）。请检查网络后重试。',
        {'e': '$e'},
      ));
    }
    return parseWxFeedInfo(res.body, httpStatus: res.statusCode);
  }
}

/// 需要用户先登录腾讯元宝：UI 层捕获后弹说明 + 打开官方登录页，
/// 登录完成自动重试解析。不是普通失败，不走后端回退。
class YuanbaoLoginRequiredException extends StreamSourceException {
  YuanbaoLoginRequiredException(super.message);
}

/// 是否视频号分享链接（纯函数，可单测）：
/// weixin.qq.com/sph/<id> 或 channels.weixin.qq.com 预览页。
bool isWechatChannelsUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return false;
  final host = uri.host.toLowerCase();
  if ((host == 'weixin.qq.com' || host.endsWith('.weixin.qq.com')) &&
      uri.path.startsWith('/sph/')) {
    return true;
  }
  if (host == 'channels.weixin.qq.com' &&
      uri.path.contains('finder-preview')) {
    return true;
  }
  return false;
}

/// 归一成 weixin.qq.com/sph/<id>（元宝接口认这个形态）。
String normalizeWechatChannelsUrl(String url) {
  final m = RegExp(r'/sph/([A-Za-z0-9_-]{6,})').firstMatch(url) ??
      RegExp(r'[?&]id=([A-Za-z0-9_-]{6,})').firstMatch(url);
  if (m != null) return 'https://weixin.qq.com/sph/${m.group(1)}';
  return url;
}

/// 在元宝页面上下文执行的解析表达式：同源 fetch 自动带登录
/// Cookie，返回响应文本。shareUrl 经 jsonEncode 安全嵌入。
String yuanbaoParseJs(String shareUrl) {
  final u = jsonEncode(shareUrl);
  return "(async function(){"
      "var r=await fetch('https://yuanbao.tencent.com/api/weixin/get_parse_result',{"
      "method:'POST',headers:{'content-type':'application/json'},"
      "credentials:'include',"
      "body:JSON.stringify({type:'video_channel_url',url:$u,scene:1})});"
      "var t=await r.text();"
      "return JSON.stringify({status:r.status,body:t});"
      "})()";
}

/// 元宝解析换到的临时凭证。
class WxParseCredential {
  const WxParseCredential({required this.token, required this.exportId});
  final String token;

  /// playable_url 里的 eid（不是 wx_export_id，用错会报
  /// 「此内容暂时无法播放」）。
  final String exportId;
}

/// 解析元宝接口响应（纯函数，可单测）。登录态问题抛
/// [YuanbaoLoginRequiredException]，其余如实分类报错，
/// 附诊断摘要（状态码/code，不含凭证）。
WxParseCredential parseYuanbaoParseResult(String evalText) {
  Map<String, dynamic> outer;
  try {
    outer = jsonDecode(evalText) as Map<String, dynamic>;
  } catch (_) {
    throw StreamSourceException(S.tr(
      '视频号解析失败：腾讯元宝没有返回可识别的结果（接口可能已变化）。可以稍后重试，或在微信里用官方保存。',
    ));
  }
  final status = (outer['status'] as num?)?.toInt() ?? 0;
  final body = '${outer['body'] ?? ''}';
  if (status == 401 || status == 403) {
    throw YuanbaoLoginRequiredException(S.tr(
      '解析视频号需要先登录腾讯元宝（用你自己的账号，登录态只留在这台设备上）。登录后会自动重试。',
    ));
  }
  Map<String, dynamic> json;
  try {
    json = jsonDecode(body) as Map<String, dynamic>;
  } catch (_) {
    // 非 JSON 多半是登录页/风控页。
    throw YuanbaoLoginRequiredException(S.tr(
      '解析视频号需要先登录腾讯元宝（用你自己的账号，登录态只留在这台设备上）。登录后会自动重试。',
    ));
  }
  final data = json['data'];
  final playable =
      data is Map ? '${data['playable_url'] ?? ''}' : '';
  if (playable.isEmpty) {
    final code = json['code'];
    final msg = '${json['msg'] ?? json['message'] ?? ''}';
    if (isWxAuthFailure(code, msg)) {
      throw YuanbaoLoginRequiredException(S.tr(
        '腾讯元宝登录态已过期，需要重新登录（用你自己的账号）。登录后会自动重试。',
      ));
    }
    throw StreamSourceException(S.tr(
      '视频号解析失败：腾讯元宝没有返回播放凭证（code={c}）。这个视频可能是付费/私密内容，或链接已过期；可以在微信里确认能播后再贴，或用官方保存。',
      {'c': '$code'},
    ));
  }
  final uri = Uri.tryParse(playable);
  final token = uri?.queryParameters['token'] ?? '';
  final eid = uri?.queryParameters['eid'] ?? '';
  if (token.isEmpty || eid.isEmpty) {
    throw StreamSourceException(S.tr(
      '视频号解析失败：播放凭证不完整（接口可能已变化）。可以稍后重试，或在微信里用官方保存。',
    ));
  }
  return WxParseCredential(token: token, exportId: eid);
}

/// 元宝错误是否登录态问题（纯函数，可单测）。
bool isWxAuthFailure(Object? code, String msg) {
  final c = '$code';
  if (c == '401' || c == '403' || c == '-401' || c == '10001') return true;
  final m = msg.toLowerCase();
  return m.contains('登录') ||
      m.contains('login') ||
      m.contains('unauthorized') ||
      m.contains('未授权');
}

/// feed 接口解析结果。
class WxChannelsVideo {
  const WxChannelsVideo({
    required this.title,
    required this.author,
    required this.videoUrl,
    required this.decodeKey,
    this.coverUrl = '',
  });
  final String title;
  final String author;
  final String videoUrl;

  /// ISAAC64 解密密钥（uint64 位模式）；0 = 未加密。
  final int decodeKey;
  final String coverUrl;
}

/// 解析 get_feed_info 响应（纯函数，可单测）。
WxChannelsVideo parseWxFeedInfo(String body, {int httpStatus = 200}) {
  Map<String, dynamic> json;
  try {
    json = jsonDecode(body) as Map<String, dynamic>;
  } catch (_) {
    throw StreamSourceException(S.tr(
      '视频号解析失败：视频号接口没有返回可识别的结果（HTTP {c}，接口可能已变化）。可以稍后重试，或在微信里用官方保存。',
      {'c': '$httpStatus'},
    ));
  }
  final data = json['data'];
  final feedInfo = data is Map ? data['feedInfo'] : null;
  if (feedInfo is! Map) {
    final errMsg = '${(data is Map ? data['errMsg'] : null) ?? json['errMsg'] ?? ''}';
    throw StreamSourceException(wxFeedErrorMessage(errMsg, httpStatus));
  }
  // h264 优先（兼容性好）；个别视频只有 h265。
  String pickUrl() {
    for (final key in ['h264VideoInfo', 'h265VideoInfo']) {
      final node = feedInfo[key];
      if (node is Map) {
        final u = '${node['videoUrl'] ?? ''}';
        if (u.startsWith('http')) return u;
      }
    }
    final u = '${feedInfo['videoUrl'] ?? ''}';
    return u.startsWith('http') ? u : '';
  }

  final videoUrl = pickUrl();
  if (videoUrl.isEmpty) {
    final errMsg = '${feedInfo['errMsg'] ?? ''}';
    throw StreamSourceException(wxFeedErrorMessage(errMsg, httpStatus));
  }
  final authorInfo = data is Map ? data['authorInfo'] : null;
  final author =
      authorInfo is Map ? '${authorInfo['nickname'] ?? ''}' : '';
  final desc = '${feedInfo['description'] ?? ''}'.split('\n').first.trim();
  return WxChannelsVideo(
    title: desc.isNotEmpty
        ? (desc.length > 80 ? desc.substring(0, 80) : desc)
        : (author.isNotEmpty ? author : ''),
    author: author,
    videoUrl: videoUrl,
    decodeKey: parseWxDecodeKey(feedInfo['decodeKey']),
    coverUrl: '${feedInfo['coverUrl'] ?? ''}',
  );
}

/// decodeKey 可能是数字或字符串，uint64 可能超过有符号范围：
/// 经 BigInt 转成 64 位位模式。缺失/非法 → 0（未加密）。
int parseWxDecodeKey(Object? raw) {
  if (raw == null) return 0;
  try {
    final v = BigInt.parse('$raw'.trim());
    return v.toSigned(64).toInt();
  } catch (_) {
    return 0;
  }
}

/// feed 接口错误分类文案（纯函数，可单测）。
String wxFeedErrorMessage(String errMsg, int httpStatus) {
  final m = errMsg;
  if (m.contains('付费') || m.contains('会员') || m.contains('购买')) {
    return S.tr('这个视频号视频是付费/会员内容，App 内解析不绕过付费墙。请在微信里观看，或用官方保存。');
  }
  if (m.contains('私密') || m.contains('仅') && m.contains('可见')) {
    return S.tr('这个视频号视频是私密内容，App 内解析拿不到播放地址。请在微信里观看。');
  }
  if (m.contains('删除') || m.contains('不存在') || m.contains('下架')) {
    return S.tr('这个视频号视频可能已被删除或下架，拿不到播放地址。');
  }
  if (m.contains('地区') || m.contains('区域')) {
    return S.tr('这个视频号视频有地区限制，当前网络下拿不到播放地址（本工具不绕地区限制）。');
  }
  if (m.contains('暂时无法播放') || m.contains('过期')) {
    return S.tr('视频号播放凭证已失效或内容暂时无法播放。请重新复制分享链接再贴一次。');
  }
  return S.tr(
    '视频号解析失败：视频号接口没有返回播放地址（HTTP {c}{m}）。可能是付费/私密内容或接口已变化；可以在微信里确认能播后再贴，或用官方保存。',
    {'c': '$httpStatus', 'm': m.isEmpty ? '' : '，$m'},
  );
}

/// 本机解密代理：loopback HTTP 服务，边拉上游边解密文件头，
/// 播放器与整文件下载都拿到明文 MP4。支持 Range（播放器
/// seek / 分段拉流），只绑 127.0.0.1，不对外提供服务；
/// 条目只保留最近几个，旧凭证随解析过期自然失效。
class WxDecryptProxy {
  WxDecryptProxy._();
  static final WxDecryptProxy instance = WxDecryptProxy._();

  HttpServer? _server;
  final Map<String, _WxProxyEntry> _entries = {};
  int _seq = 0;

  /// 注册一条上游地址，返回本机代理 URL（.mp4 后缀让播放器/
  /// 下载判定按单文件处理）。
  Future<String> register({
    required String upstreamUrl,
    required int decodeKey,
    Map<String, String> headers = const {},
  }) async {
    await _ensureServer();
    final id = 'wx${_seq++}';
    _entries[id] = _WxProxyEntry(upstreamUrl, decodeKey, headers);
    // 只留最近 8 条，避免旧凭证长期驻留内存。
    while (_entries.length > 8) {
      _entries.remove(_entries.keys.first);
    }
    return 'http://127.0.0.1:${_server!.port}/$id.mp4';
  }

  /// 是否本机解密代理地址（最近播放不记这种临时地址）。
  static bool isProxyUrl(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.host == '127.0.0.1' &&
        RegExp(r'^/wx\d+\.mp4$').hasMatch(uri.path);
  }

  Future<void> _ensureServer() async {
    if (_server != null) return;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen(_handle, onError: (_) {});
  }

  Future<void> _handle(HttpRequest req) async {
    final id = req.uri.pathSegments.isEmpty
        ? ''
        : req.uri.pathSegments.first.replaceAll('.mp4', '');
    final entry = _entries[id];
    if (entry == null ||
        (req.method != 'GET' && req.method != 'HEAD')) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final client = HttpClient();
    try {
      final upstream = await client.getUrl(Uri.parse(entry.upstreamUrl));
      entry.headers.forEach(upstream.headers.set);
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range != null) upstream.headers.set(HttpHeaders.rangeHeader, range);
      final res = await upstream.close();
      final out = req.response;
      out.statusCode = res.statusCode;
      out.headers.contentType = ContentType('video', 'mp4');
      out.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final contentRange = res.headers.value(HttpHeaders.contentRangeHeader);
      if (contentRange != null) {
        out.headers.set(HttpHeaders.contentRangeHeader, contentRange);
      }
      if (res.contentLength >= 0) out.contentLength = res.contentLength;
      if (req.method == 'HEAD') {
        await res.drain<void>();
        await out.close();
        return;
      }
      // 本段字节在文件中的绝对起始偏移（解密只作用于前 128KiB）。
      var offset = parseRangeStart(contentRange) ?? 0;
      final keystream = entry.decodeKey == 0
          ? null
          : Isaac64(entry.decodeKey).keystream(wxChannelsEncLimit);
      await for (final chunk in res) {
        List<int> data = chunk;
        if (keystream != null && offset < wxChannelsEncLimit) {
          final buf = Uint8List.fromList(chunk);
          decryptRangeInPlace(buf, offset, keystream);
          data = buf;
        }
        offset += chunk.length;
        out.add(data);
      }
      await out.close();
    } catch (_) {
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
    } finally {
      client.close(force: true);
    }
  }
}

class _WxProxyEntry {
  const _WxProxyEntry(this.upstreamUrl, this.decodeKey, this.headers);
  final String upstreamUrl;
  final int decodeKey;
  final Map<String, String> headers;
}

/// 从 Content-Range 头取起始偏移（纯函数，可单测）。
int? parseRangeStart(String? contentRange) {
  if (contentRange == null) return null;
  final m = RegExp(r'bytes\s+(\d+)-').firstMatch(contentRange);
  return m == null ? null : int.tryParse(m.group(1)!);
}

/// 把 [data]（文件绝对偏移 [offset] 起）与 keystream 对应段
/// XOR 解密，就地修改（纯函数，可单测）。超出加密区的部分
/// 不动。
void decryptRangeInPlace(Uint8List data, int offset, Uint8List keystream) {
  final end = offset + data.length;
  final limit = end < keystream.length ? end : keystream.length;
  for (var pos = offset; pos < limit; pos++) {
    data[pos - offset] ^= keystream[pos];
  }
}
