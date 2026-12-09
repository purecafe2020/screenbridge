import 'dart:convert';

import 'package:http/http.dart' as http;

import 'hls_recorder.dart';
import 'l10n.dart';
import 'stream_resolver.dart';

/// YouTube 解析器：把用户贴的 YouTube 视频链接解析成可播放的合成流。
///
/// 实现路线与开源生态一致（youtube_explode_dart 3.x 同路线）：公开的
/// Innertube player 接口 + ANDROID 客户端（androidSdkless，不带
/// androidSdkVersion、不需要 PO Token）。只用游客身份，不用 API key、
/// 不要求、不读取、更不保存用户的 YouTube 登录态。
///
/// 合规底线（与 docs/parsing-compliance.md 对应，代码层面强制）：
/// - 只解析用户主动粘贴的单条视频链接，不批量抓取、不爬频道/搜索；
/// - playabilityStatus 非 OK（需登录、会员、年龄验证、私密/已删除）
///   时如实报错，不尝试任何绕过（不伪造身份、不借用他人 Cookie）；
/// - 只取带声音的合成流（formats 里带直接 url 的 muxed 流，最高
///   720p）；只有分离音视频流时如实说明，不解密签名、不硬拼合流；
/// - 解析全程在本机直连 YouTube 公开接口，不经任何第三方服务器。
class YoutubeResolver implements StreamResolver {
  const YoutubeResolver();

  @override
  String get label => 'YouTube';

  @override
  String get inputHint => S.tr('贴 YouTube 视频链接');

  @override
  bool canHandle(String url) {
    final u = url.toLowerCase();
    return u.contains('youtube.com') ||
        u.contains('youtu.be') ||
        extractYoutubeVideoId(url) != null;
  }

  @override
  Future<ResolvedStream> resolve(String url) async {
    final id = extractYoutubeVideoId(url);
    if (id == null) {
      throw StreamSourceException(S.tr(
          '没有在这条链接里找到 YouTube 视频 ID，请贴完整的 YouTube 视频链接。'));
    }
    final api = _YoutubeApi();
    final json = await api.player(id);
    final stream = parseYoutubePlayerResponse(json);
    final name = stream.qualityLabel.isEmpty
        ? stream.title
        : '${stream.title} · ${stream.qualityLabel}';
    return ResolvedStream(
      channels: [
        StreamChannel(name: name, url: stream.url, group: 'YouTube')
      ],
      sourceUrl: url,
    );
  }
}

/// 从任意粘贴文本中提取 11 位 YouTube 视频 ID（链接、分享文案里都行）。
String? extractYoutubeVideoId(String text) {
  final t = text.trim();
  if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(t)) return t;
  Uri? uri;
  try {
    uri = Uri.parse(t);
  } catch (_) {
    uri = null;
  }
  if (uri != null) {
    final v = uri.queryParameters['v'];
    if (v != null && RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(v)) return v;
    final host = uri.host.toLowerCase();
    if (host == 'youtu.be' || host.endsWith('.youtu.be')) {
      final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.first : '';
      if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(seg)) return seg;
    }
    if (uri.pathSegments.length >= 2) {
      final head = uri.pathSegments[0];
      if (head == 'shorts' ||
          head == 'live' ||
          head == 'embed' ||
          head == 'v') {
        final seg = uri.pathSegments[1];
        if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(seg)) return seg;
      }
    }
  }
  // 分享文案里混着链接时兜底：按特征串抠第一个合法 ID
  final m = RegExp(r'(?:v=|youtu\.be/|/(?:shorts|live|embed|v)/)'
          r'([A-Za-z0-9_-]{11})')
      .firstMatch(t);
  return m?.group(1);
}

/// 解析出的可播放合成流（纯函数，可单测）。
class YoutubeStream {
  const YoutubeStream(
      {required this.title, required this.url, required this.qualityLabel});
  final String title;
  final String url;
  final String qualityLabel;
}

/// 解析 Innertube player 接口 JSON，取带声音的合成流地址（纯函数，可单测）。
/// 没有合成流（只有分离音视频流 / 无权播放）时如实抛错，绝不硬拼、绝不绕过。
YoutubeStream parseYoutubePlayerResponse(Map<String, dynamic> json) {
  final ps = json['playabilityStatus'] as Map<String, dynamic>?;
  final status = (ps?['status'] as String? ?? '').toUpperCase();
  if (status != 'OK') {
    if (status == 'LOGIN_REQUIRED') {
      throw StreamSourceException(S.tr(
        '这个视频需要登录、会员或年龄验证，本工具不绕过权限，请用你有权限的官方方式观看。',
      ));
    }
    final reason = (ps?['reason'] as String?)?.trim();
    if (reason != null && reason.isNotEmpty) {
      throw StreamSourceException(
        S.tr('这个视频不可播：{r}', {'r': reason}),
      );
    }
    throw StreamSourceException(S.tr('YouTube 接口没有返回播放信息，解析停止。'));
  }
  final vd = json['videoDetails'] as Map<String, dynamic>?;
  final title = (vd?['title'] as String? ?? '').trim();
  if (vd?['isLiveContent'] == true) {
    throw StreamSourceException(S.tr('这个视频是直播，直播流暂不支持解析。'));
  }
  final sd = json['streamingData'] as Map<String, dynamic>?;
  if (sd == null) {
    throw StreamSourceException(S.tr('YouTube 接口没有返回播放信息，解析停止。'));
  }
  final formats = (sd['formats'] as List?) ?? const [];
  // 只取带直接 url 的合成流：signatureCipher 的不解密、不取；
  // 最高 720p；同清晰度优先 mp4。
  Map<String, dynamic>? best;
  var bestHeight = -1;
  for (final f in formats) {
    final m = f as Map<String, dynamic>;
    final url = m['url'] as String?;
    if (url == null || url.isEmpty) continue;
    final mime = (m['mimeType'] as String? ?? '').toLowerCase();
    if (!mime.contains('video/')) continue;
    final height = (m['height'] as num?)?.toInt() ?? 0;
    if (height > 720) continue;
    final isMp4 = mime.contains('video/mp4');
    if (best == null) {
      best = m;
      bestHeight = height;
      continue;
    }
    final bestIsMp4 =
        (best['mimeType'] as String? ?? '').toLowerCase().contains('video/mp4');
    if (height > bestHeight || (height == bestHeight && isMp4 && !bestIsMp4)) {
      best = m;
      bestHeight = height;
    }
  }
  if (best == null) {
    throw StreamSourceException(S.tr(
      'YouTube 没有给出可直接播放的合成流：这个视频只有分离的音视频流，需要合流后才能带声播放，合流是二期。本工具不解密签名、不硬拼。',
    ));
  }
  final url = best['url'] as String;
  return YoutubeStream(
    title: title.isEmpty ? 'YouTube' : title,
    url: url,
    qualityLabel: (best['qualityLabel'] as String?) ?? '',
  );
}

/// Innertube player 接口的薄封装：ANDROID 客户端（sdkless，不带
/// androidSdkVersion、不需要 PO Token），与 youtube_explode_dart 3.x
/// 的默认客户端一致；不带 API key、不带任何登录态。
class _YoutubeApi {
  static const String _playerUrl =
      'https://www.youtube.com/youtubei/v1/player?prettyPrint=false';
  static const String _ua =
      'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip';

  Future<Map<String, dynamic>> player(String videoId) async {
    final body = {
      'context': {
        'client': {
          'clientName': 'ANDROID',
          'clientVersion': '20.10.38',
          'userAgent': _ua,
          'hl': 'en',
          'timeZone': 'UTC',
          'utcOffsetMinutes': 0,
          'osName': 'Android',
          'osVersion': '11',
        },
      },
      'videoId': videoId,
    };
    final res = await http
        .post(
          Uri.parse(_playerUrl),
          headers: {
            'Content-Type': 'application/json',
            'User-Agent': _ua,
            'X-Youtube-Client-Name': 'ANDROID',
            'X-Youtube-Client-Version': '20.10.38',
            'Origin': 'https://www.youtube.com',
            'Sec-Fetch-Mode': 'navigate',
          },
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException(
        S.tr('YouTube 接口请求失败：HTTP {c}。', {'c': '${res.statusCode}'}),
      );
    }
    final decoded = jsonDecode(res.body);
    if (decoded is! Map<String, dynamic>) {
      throw StreamSourceException(S.tr('YouTube 接口没有返回播放信息，解析停止。'));
    }
    return decoded;
  }
}
