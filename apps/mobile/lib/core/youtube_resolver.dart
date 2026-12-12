import 'dart:convert';

import 'package:http/http.dart' as http;

import 'hls_recorder.dart';
import 'l10n.dart';
import 'stream_resolver.dart';

/// YouTube 解析器：把用户贴的 YouTube 视频链接解析成可播放的合成流。
///
/// 实现路线与开源生态一致（yt-dlp / youtube_explode_dart 同路线）：
/// 公开的 Innertube player 接口，依次尝试多个游客客户端
/// （ANDROID sdkless → ANDROID_VR → WEB_EMBEDDED_PLAYER → IOS）。
/// 不同客户端给出的格式集不同：有的只给分离流、有的给合成流，
/// 单客户端必然间歇失败（2026-12-12 真机实测）。只用游客身份，
/// 不用 API key、不要求、不读取、更不保存用户的 YouTube 登录态；
/// 全部客户端都拿不到合成流时，若用户配置了自己的解析服务，
/// 自动转交解析服务（yt-dlp 在用户自己的服务器上处理），
/// 仍失败才如实报错。
///
/// 合规底线（与 docs/parsing-compliance.md 对应，代码层面强制）：
/// - 只解析用户主动粘贴的单条视频链接，不批量抓取、不爬频道/搜索；
/// - playabilityStatus 非 OK（需登录、会员、年龄验证、私密/已删除）
///   时如实报错，不尝试任何绕过（不伪造身份、不借用他人 Cookie）；
/// - 只取带声音的合成流（formats 里带直接 url 的 muxed 流）或
///   直播的 hlsManifestUrl；只有分离音视频流时换客户端再试、
///   再转交用户自己的解析服务，不解密签名、不硬拼合流；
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
    YoutubeStream? best;
    StreamSourceException? lastFailure;
    for (final client in youtubeClientProfiles) {
      final Map<String, dynamic> json;
      try {
        json = await api.player(id, client);
      } on StreamSourceException catch (e) {
        lastFailure = e;
        continue;
      }
      final outcome = tryParseYoutubePlayerResponse(json);
      final stream = outcome.stream;
      if (stream != null) {
        if (best == null || stream.height > best.height) best = stream;
        // 拿到 360p 以上合成流就够播，不再逐个客户端耗时间；
        // 只有更低清晰度时继续试，取各客户端里最好的。
        if (best.height >= 360) break;
        continue;
      }
      lastFailure = StreamSourceException(outcome.failureMessage);
      // 明确不可播（已删除/私密等 ERROR）换客户端也不会变，
      // 直接停；登录墙/无合成流则继续换客户端试。
      if (outcome.failureKind == YoutubeFailureKind.unavailable) break;
    }
    if (best != null) {
      final stream = best;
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
    // App 内全部客户端都拿不到：转交用户自己的解析服务再试，
    // 没有配置或同样失败才如实报错。
    return resolveViaBackendOrThrow(
      url,
      lastFailure ??
          StreamSourceException(S.tr('YouTube 接口没有返回播放信息，解析停止。')),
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
  const YoutubeStream({
    required this.title,
    required this.url,
    required this.qualityLabel,
    this.height = 0,
  });
  final String title;
  final String url;
  final String qualityLabel;
  final int height;
}

enum YoutubeFailureKind {
  /// 需要登录/会员/年龄验证。
  loginRequired,

  /// 已删除/私密/不可见，换客户端也不会变。
  unavailable,

  /// 可播但只有分离音视频流，没有合成流。
  noMuxed,

  /// 接口没给播放信息等其他情况。
  other,
}

class YoutubeParseOutcome {
  const YoutubeParseOutcome._(this.stream, this.failureKind, this.failureMessage);
  factory YoutubeParseOutcome.ok(YoutubeStream stream) =>
      YoutubeParseOutcome._(stream, null, '');
  factory YoutubeParseOutcome.fail(YoutubeFailureKind kind, String message) =>
      YoutubeParseOutcome._(null, kind, message);

  final YoutubeStream? stream;
  final YoutubeFailureKind? failureKind;
  final String failureMessage;
}

/// 解析 Innertube player 接口 JSON，取带声音的合成流地址（纯函数，可单测）。
/// 没有合成流（只有分离音视频流 / 无权播放）时如实抛错，绝不硬拼、绝不绕过。
YoutubeStream parseYoutubePlayerResponse(Map<String, dynamic> json) {
  final outcome = tryParseYoutubePlayerResponse(json);
  final stream = outcome.stream;
  if (stream != null) return stream;
  throw StreamSourceException(outcome.failureMessage);
}

/// outcome 版：失败不抛错，带分类返回，供多客户端重试决策。
YoutubeParseOutcome tryParseYoutubePlayerResponse(Map<String, dynamic> json) {
  final ps = json['playabilityStatus'] as Map<String, dynamic>?;
  final status = (ps?['status'] as String? ?? '').toUpperCase();
  if (status != 'OK') {
    if (status == 'LOGIN_REQUIRED') {
      return YoutubeParseOutcome.fail(
        YoutubeFailureKind.loginRequired,
        S.tr('这个视频需要登录、会员或年龄验证，本工具不绕过权限，请用你有权限的官方方式观看。'),
      );
    }
    final reason = (ps?['reason'] as String?)?.trim();
    if (reason != null && reason.isNotEmpty) {
      return YoutubeParseOutcome.fail(
        YoutubeFailureKind.unavailable,
        S.tr('这个视频不可播：{r}', {'r': reason}),
      );
    }
    return YoutubeParseOutcome.fail(
      YoutubeFailureKind.other,
      S.tr('YouTube 接口没有返回播放信息，解析停止。'),
    );
  }
  final vd = json['videoDetails'] as Map<String, dynamic>?;
  final title = (vd?['title'] as String? ?? '').trim();
  final sd = json['streamingData'] as Map<String, dynamic>?;
  if (vd?['isLiveContent'] == true) {
    // 直播给 hlsManifestUrl 就直接播（音画合一的 HLS 清单）；
    // 没给才如实说明不支持。
    final hls = sd?['hlsManifestUrl'] as String?;
    if (hls != null && hls.isNotEmpty) {
      return YoutubeParseOutcome.ok(YoutubeStream(
        title: title.isEmpty ? 'YouTube' : title,
        url: hls,
        qualityLabel: S.tr('直播'),
      ));
    }
    return YoutubeParseOutcome.fail(
      YoutubeFailureKind.other,
      S.tr('这个视频是直播，接口没有给出可播放的直播流。'),
    );
  }
  if (sd == null) {
    return YoutubeParseOutcome.fail(
      YoutubeFailureKind.other,
      S.tr('YouTube 接口没有返回播放信息，解析停止。'),
    );
  }
  final formats = (sd['formats'] as List?) ?? const [];
  // 只取带直接 url 的合成流：signatureCipher 的不解密、不取。
  // 偏好 ≤720p 里最高的（带宽与清晰度平衡）；只有更高清晰度
  // 合成流时取其中最低的；同清晰度优先 mp4。
  Map<String, dynamic>? best;
  var bestHeight = -1;
  int rank(int height) => height <= 720 ? height : 720 - (height - 720);
  for (final f in formats) {
    if (f is! Map) continue;
    final m = f.cast<String, dynamic>();
    final url = m['url'] as String?;
    if (url == null || url.isEmpty) continue;
    final mime = (m['mimeType'] as String? ?? '').toLowerCase();
    if (!mime.contains('video/')) continue;
    // 合成流的 mime 带双 codecs（avc1+mp4a）；只有视频 codec 的
    // 是分离流，即便出现在 formats 里也不取（播出来没声音）。
    if (mime.contains('codecs=') &&
        !mime.contains('mp4a') &&
        !mime.contains('opus')) {
      continue;
    }
    final height = (m['height'] as num?)?.toInt() ?? 0;
    final isMp4 = mime.contains('video/mp4');
    if (best == null) {
      best = m;
      bestHeight = height;
      continue;
    }
    final bestIsMp4 =
        (best['mimeType'] as String? ?? '').toLowerCase().contains('video/mp4');
    if (rank(height) > rank(bestHeight) ||
        (height == bestHeight && isMp4 && !bestIsMp4)) {
      best = m;
      bestHeight = height;
    }
  }
  if (best == null) {
    return YoutubeParseOutcome.fail(
      YoutubeFailureKind.noMuxed,
      S.tr('YouTube 没有给出可直接播放的合成流：这个视频只有分离的音视频流。本工具不解密签名、不硬拼；配置自建解析服务后可自动转交处理。'),
    );
  }
  final url = best['url'] as String;
  return YoutubeParseOutcome.ok(YoutubeStream(
    title: title.isEmpty ? 'YouTube' : title,
    url: url,
    qualityLabel: (best['qualityLabel'] as String?) ?? '',
    height: bestHeight,
  ));
}

/// Innertube 游客客户端配置。顺序按「给合成流的概率」排：
/// ANDROID sdkless（youtube_explode_dart 默认）→ ANDROID_VR
/// （yt-dlp 当前主力，无需 PO Token）→ WEB_EMBEDDED_PLAYER
/// （仅可嵌入视频）→ IOS。任一客户端的格式集都可能只有分离流，
/// 所以逐个试；全部失败再转交用户自己的解析服务。
class YoutubeClientProfile {
  const YoutubeClientProfile({
    required this.clientName,
    required this.clientVersion,
    required this.userAgent,
    this.clientFields = const {},
    this.embedUrl,
  });

  final String clientName;
  final String clientVersion;
  final String userAgent;
  final Map<String, dynamic> clientFields;
  final String? embedUrl;
}

const youtubeClientProfiles = <YoutubeClientProfile>[
  YoutubeClientProfile(
    clientName: 'ANDROID',
    clientVersion: '20.10.38',
    userAgent:
        'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip',
    clientFields: {'osName': 'Android', 'osVersion': '11'},
  ),
  YoutubeClientProfile(
    clientName: 'ANDROID_VR',
    clientVersion: '1.65.10',
    userAgent:
        'com.google.android.apps.youtube.vr.oculus/1.65.10 '
        '(Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
    clientFields: {
      'deviceMake': 'Oculus',
      'deviceModel': 'Quest 3',
      'androidSdkVersion': 32,
      'osName': 'Android',
      'osVersion': '12L',
    },
  ),
  YoutubeClientProfile(
    clientName: 'WEB_EMBEDDED_PLAYER',
    clientVersion: '1.20250219.01.00',
    userAgent:
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0.6099.230 Safari/537.36',
    embedUrl: 'https://www.youtube.com/',
  ),
  YoutubeClientProfile(
    clientName: 'IOS',
    clientVersion: '20.10.4',
    userAgent:
        'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_2 '
        'like Mac OS X;)',
    clientFields: {
      'deviceMake': 'Apple',
      'deviceModel': 'iPhone16,2',
      'osName': 'iPhone',
      'osVersion': '18.2.22C152',
    },
  ),
];

/// Innertube player 接口的薄封装：游客身份，不带 API key、
/// 不带任何登录态。
class _YoutubeApi {
  static const String _playerUrl =
      'https://www.youtube.com/youtubei/v1/player?prettyPrint=false';

  Future<Map<String, dynamic>> player(
      String videoId, YoutubeClientProfile client) async {
    final body = <String, dynamic>{
      'context': {
        'client': {
          'clientName': client.clientName,
          'clientVersion': client.clientVersion,
          'userAgent': client.userAgent,
          'hl': 'en',
          'timeZone': 'UTC',
          'utcOffsetMinutes': 0,
          ...client.clientFields,
        },
        if (client.embedUrl != null)
          'thirdParty': {'embedUrl': client.embedUrl},
      },
      'videoId': videoId,
      'contentCheckOk': true,
      'racyCheckOk': true,
    };
    final http.Response res;
    try {
      res = await http
          .post(
            Uri.parse(_playerUrl),
            headers: {
              'Content-Type': 'application/json',
              'User-Agent': client.userAgent,
              'X-Youtube-Client-Name': client.clientName,
              'X-Youtube-Client-Version': client.clientVersion,
              'Origin': 'https://www.youtube.com',
              'Sec-Fetch-Mode': 'navigate',
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      throw StreamSourceException(
        S.tr('连不上 YouTube 接口：{e}。请检查网络（海外站点常需代理）。', {'e': '$e'}),
      );
    }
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
