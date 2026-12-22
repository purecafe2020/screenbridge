import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'bilibili_resolver.dart';
import 'douyin_resolver.dart';
import 'hls_playlist.dart' show decodePlaylistBytes;
import 'hls_recorder.dart';
import 'playback_probe.dart' show installEgressProxyOverride;
import '../core/l10n.dart';
import 'parse_backend.dart';
import 'web_share_resolver.dart';
import 'wechat_channels_resolver.dart';
import 'youtube_resolver.dart';

/// 一条链接解析后的结果：可播放地址 + 可选频道列表。
///
/// - HLS 单流：channels 里一条 url 为空的占位，播放时用原始地址（沿用现有约定）。
/// - IPTV 列表：channels 是解析出的多条频道。
/// - 平台/网盘直链：channels 里一条带真实直链的频道。
class ResolvedStream {
  const ResolvedStream({required this.channels, this.sourceUrl = '', this.diagnostics = ''});

  final List<StreamChannel> channels;
  final String sourceUrl;

  /// 解析过程诊断（如 YouTube 逐客户端收集结果），供复制诊断。
  final String diagnostics;
}

/// 来源解析器接口。新增来源只需加一个实现，不动 UI。
abstract class StreamResolver {
  /// 展示名（分段控件用）。
  String get label;

  /// 这份链接是否可能属于本来源。
  bool canHandle(String url);

  /// 把链接解析为可播放的频道列表。
  Future<ResolvedStream> resolve(String url);

  /// 输入区提示文案（各来源告诉用户该贴什么）。
  String get inputHint;
}

/// 解析入口统一刷新出口检测（P1）：此前只有 YouTube
/// 解析前刷新，用户中途开关系统代理后其它平台解析仍用
/// 启动时的旧出口。TTL 内秒回；失败不拖垮解析。
Future<void> refreshEgressBeforeResolve() async {
  try {
    await installEgressProxyOverride();
  } catch (_) {}
}

/// 判断一条链接是否是可直接播放的媒体直链。
bool isDirectMediaUrl(String url) {
  final path = url.split('?').first.split('#').first.toLowerCase();
  return path.endsWith('.m3u8') ||
      path.endsWith('.m3u') ||
      path.endsWith('.mp4') ||
      path.endsWith('.webm') ||
      path.endsWith('.mov') ||
      path.endsWith('.m4a') ||
      path.endsWith('.mkv') ||
      path.endsWith('.ts');
}

/// M3U / HLS —— 标准协议解析器，真正可用。
class M3uStreamResolver implements StreamResolver {
  const M3uStreamResolver();

  @override
  String get label => 'M3U';

  @override
  String get inputHint => 'http://.../playlist.m3u8';

  @override
  bool canHandle(String url) {
    final u = url.toLowerCase();
    return u.contains('#extm3u') ||
        u.contains('.m3u8') ||
        u.contains('.m3u') ||
        u.contains('#genre#') ||
        RegExp(r'\.txt(\?|#|$)').hasMatch(u);
  }

  @override
  Future<ResolvedStream> resolve(
    String url, {
    ParseDeadline? deadline,
    http.Client? client,
    int maxBytes = kMaxPlaylistBytes,
  }) async {
    await refreshEgressBeforeResolve();
    // 粘贴的原始清单文本直接解析，不拿去 http.get（审计 #22）。
    // TXT 播单（分组,#genre#）同样走 parseAnyPlaylist。
    if (!url.trimLeft().startsWith('http')) {
      final channels = parseAnyPlaylist(url, '');
      if (channels.isNotEmpty) {
        return ResolvedStream(channels: channels, sourceUrl: '');
      }
    }
    final (body, finalUrl) = await _httpGet(url,
        deadline: deadline, client: client, maxBytes: maxBytes);
    // 相对频道地址以重定向后最终 URL 为基准（审计 #1）。
    final channels = parseAnyPlaylist(body, finalUrl);
    return ResolvedStream(channels: channels, sourceUrl: url);
  }

  /// 流式抓播单：总时限（默认 15s，含读体）+ 响应体封顶，
  /// 按字节解码（UTF-8 严格优先、GBK 回退，修国内 IPTV 台名
  /// 乱码），不再用 http 包按 charset/latin1 猜的 res.body。
  static Future<(String, String)> _httpGet(
    String url, {
    ParseDeadline? deadline,
    http.Client? client,
    int maxBytes = kMaxPlaylistBytes,
  }) async {
    final budget = deadline ?? ParseDeadline(const Duration(seconds: 15));
    final own = client == null;
    final c = client ?? http.Client();
    try {
      final res = await budget.run(c.send(http.Request('GET', Uri.parse(url))));
      if (res.statusCode != 200) {
        await readCappedBytes(res.stream,
                maxBytes: 64 * 1024, trim: true, deadline: budget)
            .catchError((_) => <int>[]);
        throw StreamSourceException('HTTP ${res.statusCode}');
      }
      final List<int> bytes;
      try {
        bytes = await readCappedBytes(res.stream,
            maxBytes: maxBytes, deadline: budget);
      } on BodyTooLargeException {
        throw StreamSourceException(S.tr(
          '播放列表过大（超过 {n} MB），已中止下载。',
          {'n': (maxBytes / 1024 / 1024).toStringAsFixed(0)},
        ));
      }
      final ct = res.headers['content-type'] ?? '';
      final charset = RegExp(r'charset\s*=\s*"?([^";\s]+)"?',
              caseSensitive: false)
          .firstMatch(ct)
          ?.group(1);
      return (
        decodePlaylistBytes(bytes, charset: charset),
        res.request?.url.toString() ?? url,
      );
    } finally {
      if (own) c.close();
    }
  }
}

/// 流媒体平台直链解析器。
///
/// 合规边界：只接受用户自己从平台拿到的 m3u8/mp4 直链，
/// 不解析分享页、不绕登录、不碰 DRM。非直链如实引导。
class PlatformStreamResolver implements StreamResolver {
  const PlatformStreamResolver();

  @override
  String get label => S.tr('流媒体平台');

  @override
  String get inputHint => S.tr('粘贴平台提供的 m3u8 / mp4 直链');

  @override
  /// Vimeo 付费账号官方提供直链（Video file links）；其余按通用直链判定。
  @override
  bool canHandle(String url) {
    final u = url.toLowerCase();
    return isDirectMediaUrl(url) || u.contains('vimeo.com') || isHongguoUrl(url);
  }

  @override
  Future<ResolvedStream> resolve(String url) async {
    // Vimeo 分享页本身不是直链，如实引导去官方 Video file links 取
    final u = url.toLowerCase();
    if (u.contains('vimeo.com') && !isDirectMediaUrl(url)) {
      throw StreamSourceException(S.tr(
        'Vimeo 请到视频库 → 三点菜单 → Video file links → Play the video → Copy Link，复制官方 m3u8/MP4 直链再粘贴（付费账号可用）。',
      ));
    }
    if (isHongguoUrl(url)) {
      throw StreamSourceException(S.tr(
        '红果短剧是广告模式闭源平台，剧集只在官方 App 内播放，本软件不解析。请在红果 App 内观看；自己录制/导出的文件可贴直链播放。',
      ));
    }
    if (!isDirectMediaUrl(url)) {
      throw StreamSourceException(
        S.tr('这不是可播放直链。请在平台自己的下载/导出功能里拿到 m3u8 或 mp4 地址再粘贴；分享页链接无法直接播放。'),
      );
    }
    return ResolvedStream(
      channels: [
        StreamChannel(
            name: S.tr('平台直链'), url: url, isLive: isLiveStreamUrl(url))
      ],
      sourceUrl: url,
    );
  }
}

/// 网盘直链解析器。
///
/// 合规边界同上：只接受用户自己拿到的媒体直链，不破解分享链接。
class CloudDiskStreamResolver implements StreamResolver {
  const CloudDiskStreamResolver();

  @override
  String get label => S.tr('网盘');

  @override
  String get inputHint => S.tr('粘贴网盘里拿到的 m3u8 / mp4 直链');

  @override
  bool canHandle(String url) => isDirectMediaUrl(url) || looksLikeCloudShare(url);

  @override
  Future<ResolvedStream> resolve(String url) async {
    if (!isDirectMediaUrl(url)) {
      throw StreamSourceException(
        S.tr('这不是可播放直链。可在网盘里对文件获取 m3u8 / mp4 直链再粘贴；或在「设置 → 解析服务」里配置解析服务后，直接贴分享链接自动换直链。')
      );
    }
    return ResolvedStream(
      channels: [StreamChannel(name: S.tr('网盘直链'), url: url)],
      sourceUrl: url,
    );
  }
}

/// 网盘域名启发：仅用于两件事——①把网盘分享页路由给网盘解析器给引导；
/// ②把解析服务来源归入「网盘」类（注册版门控分类）。不参与实际解析。
const List<String> cloudDiskHostHints = <String>[
  'lanzou', 'lanzn', 'lanos', // 蓝奏系
  'quark.cn', 'uc.cn', // 夸克 / UC
  'pan.baidu.com', 'weiyun.com', '115.com', 'caiyun.139.com', 'xunlei.com',
  'aliyundrive', 'alipan.com', // 阿里系
  '123pan', '123684.com', '123865.com', '123912.com',
  'ctfile.com', 'cowtransfer.com', // 城通 / 奶牛
];

bool looksLikeCloudShare(String url) {
  final u = url.toLowerCase();
  return cloudDiskHostHints.any(u.contains);
}

/// 社交/视频平台分享页域名启发：解析服务只认领这些明确的分享页。
/// 其余链接——尤其是没有扩展名的 IPTV 播放列表（常内嵌用户凭据）——
/// 不进解析服务：它们本来就该交给 M3U 解析器，也不该发去第三方。
const List<String> socialShareHostHints = <String>[
  'douyin.com', 'kuaishou.com', 'bilibili.com', 'b23.tv',
  'xiaohongshu.com', 'xhslink.com', 'weibo.com', 'weibo.cn',
  'ixigua.com', 'toutiao.com', 'pipix.com',
  'youtube.com', 'youtu.be', 'tiktok.com',
  'x.com', 'twitter.com', 'instagram.com', 'facebook.com', 'fb.watch',
  'reddit.com', 'redd.it', 'threads.net', 'threads.com', 'twitch.tv',
  'fb.com', 'gifshow.com', 'iesdouyin.com',
  'xuexi.cn', 'yangshipin.cn', 'v.qq.com', 'iqiyi.com', 'youku.com',
  'mgtv.com',
  // 日韩/国际流媒体（yt-dlp 有提取器者经自建网关解析；
  // DRM 平台不进此表，见 web_share_resolver 的引导名单）
  'tver.jp', 'abema.tv', 'nhk.or.jp', 'nhk.jp', 'nicovideo.jp',
  'nicochannel.jp', 'tv.naver.com', 'naver.me', 'tv.kakao.com',
  'chzzk.naver.com', 'sooplive.co.kr', 'sooplive.com', 'afreecatv.com',
  'bilibili.tv', 'iq.com', 'wetv.vip', 'viu.com',
  'mewatch.sg', 'trueid.net', 'litv.tv',
  'dailymotion.com', 'dai.ly',
];

bool looksLikeSocialShare(String url) {
  // 按 host 精确匹配，避免 x.com 误伤 pipix.com 这类域名。
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  if (host.isEmpty) return false;
  return socialShareHostHints
      .any((d) => host == d || host.endsWith('.$d'));
}

/// 解析服务（可选后端）：把分享链接交给用户配置的解析服务
/// （NFD 风格 /parser?url= 接口）换直链后直接播放。
///
/// 合规与隐私边界：
/// - App 内不含任何破解逻辑，只是把用户贴的链接发给他自己配置的服务；
/// - 登录态 / Cookie 永远不出本机（要 Cookie 的内容请自建服务并在服务侧配置）；
/// - 解析不出直链时如实报错，不做二次猜测、不假装支持。
class RemoteParserResolver implements StreamResolver {
  const RemoteParserResolver();

  @override
  String get label => S.tr('解析服务');

  @override
  String get inputHint => S.tr('贴分享链接，交给解析服务换直链');

  @override
  bool canHandle(String url) {
    // 未配置后端时不认领，交回平台/网盘解析器走「取直链引导」
    if (!ParseBackend.configured) return false;
    final u = url.toLowerCase();
    if (u.contains('#extm3u') || isDirectMediaUrl(url)) return false;
    // Vimeo 分享页继续走官方引导，不进解析服务
    if (u.contains('vimeo.com')) return false;
    // 只认领明确的分享页（网盘/社交视频平台），其余交回 M3U/播放器——
    // 避免把无扩展名的播放列表（常带凭据）误送去第三方解析（v0.14.0 回归修复）
    return looksLikeCloudShare(url) || looksLikeSocialShare(url);
  }

  @override
  Future<ResolvedStream> resolve(
    String url, {
    ParseDeadline? deadline,
    http.Client? client,
    int maxBytes = kMaxParserResponseBytes,
  }) async {
    await refreshEgressBeforeResolve();
    final base = ParseBackend.url;
    final joiner = base.endsWith('/') ? '' : '/';
    final endpoint = Uri.parse('$base${joiner}parser?url=${Uri.encodeComponent(url)}');
    // 总时限：所有重定向跳共享一份（默认 30s），不再每跳 25s
    // 叠加到两分钟；单跳上限仍 25s。响应体封顶见 _fetchNoFollow。
    final budget = deadline ?? ParseDeadline(const Duration(seconds: 30));

    // 手动跟随跳转：NFD 风格的服务对 /parser 返回 302 → 直链。
    // 不自动跟随到直链本身（那会整包下载），跳转目标已是直链时就地采用。
    Uri current = endpoint;
    var res = await _fetchNoFollow(current, budget,
        client: client, maxBytes: maxBytes);
    var hops = 0;
    while (true) {
      final loc = res.headers['location'];
      if (res.statusCode >= 300 &&
          res.statusCode < 400 &&
          loc != null &&
          loc.isNotEmpty) {
        final next = current.resolve(loc);
        if (isDirectMediaUrl(next.toString()) ||
            looksLikeExtensionlessMediaUrl(next.toString())) {
          return _single(next.toString(), source: url);
        }
        if (++hops >= 4) break;
        current = next;
        res = await _fetchNoFollow(current, budget,
            client: client, maxBytes: maxBytes);
        continue;
      }
      // 已是最终响应：若直接回的是媒体内容，地址本身就是直链
      final ct = (res.headers['content-type'] ?? '').toLowerCase();
      if (ct.contains('video/') || ct.contains('audio/')) {
        return _single(current.toString(), source: url);
      }
      break;
    }

    // 错误响应不许冒充成功：非 2xx 或 JSON code 非成功直接报错，
    // 错误信息里的文档链接绝不能当直链（审计 H4）。
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StreamSourceException(S.tr(
        '解析服务返回错误（HTTP {c}），没有可用直链。',
        {'c': '${res.statusCode}'},
      ));
    }
    if (parserBodyIndicatesError(res.body)) {
      throw StreamSourceException(S.tr('解析服务报告解析失败，没有可用直链。'));
    }
    // JSON / 文本响应兼容：{code:200,data:{url:...}} / {url:...} / 纯文本直链
    final candidate = _extractUrl(res.body);
    if (candidate != null) {
      // 服务可附带播放头（如防盗链 Referer），透传给播放器
      return _single(candidate,
          headers: extractParserHeaders(res.body), source: url);
    }

    throw StreamSourceException(S.tr(
      '解析服务没有返回可用直链（HTTP {c}）。这个链接可能不被支持；可稍后重试或在设置里更换解析服务。',
      {'c': '${res.statusCode}'},
    ));
  }

  /// GET 但不跟随重定向；受总时限 [budget] 约束（单跳上限 25s），
  /// 响应体流式封顶 [maxBytes]，超限如实报错不整包吞入。
  /// 网络错误统一转成带指引的 StreamSourceException。
  Future<({int statusCode, Map<String, String> headers, String body})>
      _fetchNoFollow(
    Uri target,
    ParseDeadline budget, {
    http.Client? client,
    int maxBytes = kMaxParserResponseBytes,
  }) async {
    final own = client == null;
    final c = client ?? http.Client();
    try {
      if (budget.expired) {
        throw TimeoutException('parse deadline exceeded', Duration.zero);
      }
      final req = http.Request('GET', target)..followRedirects = false;
      // 单跳等待不超过总剩余（budget.run）且不超过 25s 上限。
      final hop = ParseDeadline(budget.timeoutFor(const Duration(seconds: 25)));
      final res = await hop.run(c.send(req));
      final bytes =
          await readCappedBytes(res.stream, maxBytes: maxBytes, deadline: hop);
      return (
        statusCode: res.statusCode,
        headers: res.headers,
        body: utf8.decode(bytes, allowMalformed: true),
      );
    } on BodyTooLargeException {
      throw StreamSourceException(S.tr(
        '解析服务返回内容过大（超过 {n} MB），已中止读取。',
        {'n': (maxBytes / 1024 / 1024).toStringAsFixed(0)},
      ));
    } catch (e) {
      if (e is StreamSourceException) rethrow;
      throw StreamSourceException(S.tr(
        '连不上解析服务：{e}。请检查服务地址或网络，也可在设置里更换解析服务。',
        {'e': '$e'},
      ));
    } finally {
      if (own) c.close();
    }
  }

  ResolvedStream _single(String url,
          {Map<String, String> headers = const {}, String source = ''}) =>
      ResolvedStream(
        channels: [
          StreamChannel(
            name: S.tr('解析直链'),
            url: url,
            headers: headers,
            // 直播间经后端换直链后仍是直播：源链接或直链
            // 任一呈直播形态即标记，播放层按直播门控。
            isLive: isLiveSourceUrl(source) || isLiveStreamUrl(url),
          ),
        ],
        sourceUrl: source.isEmpty ? url : source,
      );

  /// 从响应里提取直链：优先 JSON 里的 url/data 等字符串字段（含嵌套），
  /// 其次是纯文本响应。都没有就返回 null（由调用方如实报错）。
  String? _extractUrl(String body) {
    final text = body.trim();
    if (text.isEmpty) return null;
    if (isDirectMediaUrl(text)) return text;
    // 纯文本单 URL 响应：解析服务回的就是直链本身，
    // 无扩展名也认（整段只有一个 URL，无文档链接混入面）。
    if (RegExp(r'^https?://\S+$').hasMatch(text) &&
        looksLikeExtensionlessMediaUrl(text)) {
      return text;
    }
    try {
      final obj = jsonDecode(text);
      final found = <(String, String)>[]; // (key, url)
      void walk(dynamic node, String key) {
        if (node is Map) {
          node.forEach((k, v) => walk(v, '$k'.toLowerCase()));
        } else if (node is List) {
          for (final v in node) {
            walk(v, key);
          }
        } else if (node is String) {
          final s = node.trim();
          if (s.startsWith('http')) found.add((key, s));
        }
      }

      walk(obj, '');
      if (found.isEmpty) return null;
      for (final (_, s) in found) {
        if (isDirectMediaUrl(s)) return s;
      }
      // 无扩展名直链：只认媒体字段名下的（url/playUrl/
      // videoUrl/streamUrl 等），文档/预览字段不冒充。
      const mediaKeys = {
        'url', 'playurl', 'play_url', 'videourl', 'video_url',
        'streamurl', 'stream_url', 'mediaurl', 'media_url',
        'downloadurl', 'download_url', 'src', 'link',
      };
      for (final (key, s) in found) {
        if (mediaKeys.contains(key) &&
            looksLikeExtensionlessMediaUrl(s)) {
          return s;
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}

/// 无扩展名媒体直链启发（纯函数）：http(s) 且路径无
/// 网页扩展名、且路径/查询带媒体特征（video/play/
/// stream/media 段或签名参数）。分享页/文档页不认。
bool looksLikeExtensionlessMediaUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return false;
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  final path = uri.path.toLowerCase();
  if (RegExp(r'\.(html?|php|aspx?|jsp|json|xml|txt)$').hasMatch(path)) {
    return false;
  }
  final last = path.split('/').where((s) => s.isNotEmpty).lastOrNull ?? '';
  if (last.contains('.')) return false; // 有扩展名走 isDirectMediaUrl
  const hints = ['video', 'play', 'stream', 'media', 'vod', 'live', 'watch'];
  if (hints.any(path.contains)) return true;
  // 带签名/过期参数的无扩展名地址多为 CDN 直链
  const sigParams = {'sig', 'signature', 'expires', 'expire', 'token', 'auth_key', 'oe'};
  return uri.queryParameters.keys
      .any((k) => sigParams.contains(k.toLowerCase()));
}


/// 解析服务连接类失败判定（纯函数）：连不上/超时/连接
/// 被关这类与链接无关的故障，提示瘦身并触发短时熔断，
/// 不把完整异常+URL 拼进用户提示淹没主错误（审核
/// 2026-12-22）。
bool isBackendConnectionFailure(String message) {
  final m = message.toLowerCase();
  return m.contains('连不上解析服务') ||
      m.contains('connection closed') ||
      m.contains('connection refused') ||
      m.contains('connection reset') ||
      m.contains('socketexception') ||
      m.contains('clientexception') ||
      m.contains('timed out') ||
      m.contains('timeout') ||
      m.contains('network is unreachable') ||
      m.contains('no route to host');
}

/// 转交失败的用户提示（纯函数）：连接类只报一句；
/// 服务有响应但解析失败才带详情（截断防刷屏）。
String backendFailureUserNote(String? failure) {
  if (failure == null || failure.isEmpty) {
    return S.tr('（已自动转交你的解析服务，同样没有解析成功。）');
  }
  if (isBackendConnectionFailure(failure)) {
    return S.tr('（解析服务连不上，已跳过转交；请检查服务是否在运行。）');
  }
  final detail = failure.length > 160 ? '${failure.substring(0, 160)}…' : failure;
  return S.tr(
    '（已自动转交你的解析服务，同样没有解析成功：{d}。若解析服务与本机走同一网络出口、或服务侧没有配置你自己的该平台账号 Cookie，平台的机器人检查/登录墙同样会拦它。）',
    {'d': detail},
  );
}

/// 解析服务连接失败短时熔断：同一服务地址 60 秒内不再
/// 重复转交（每次等超时只会拖慢并刷噪音）；换地址或
/// 转交成功即解除。时钟可注入，纯逻辑可单测。
class BackendCircuitBreaker {
  BackendCircuitBreaker({this.cooldown = const Duration(seconds: 60)});

  final Duration cooldown;
  String _url = '';
  DateTime? _openedAt;

  bool isOpen(String url, DateTime now) {
    final opened = _openedAt;
    if (opened == null || url != _url) return false;
    return now.difference(opened) < cooldown;
  }

  void recordConnectionFailure(String url, DateTime now) {
    _url = url;
    _openedAt = now;
  }

  void recordSuccess() {
    _url = '';
    _openedAt = null;
  }
}

final _backendCircuit = BackendCircuitBreaker();

/// 当前解析服务是否处于连接失败熔断期（preferBackend
/// 首转同样要尊重，不绕过熔断重复等超时）。
bool backendCircuitIsOpen() =>
    ParseBackend.configured &&
    _backendCircuit.isOpen(ParseBackend.url, DateTime.now());

/// 记录一次直转结果：连接失败开熔断，成功解除。
void noteBackendAttemptResult(String? failure) {
  if (failure == null) {
    _backendCircuit.recordSuccess();
  } else if (isBackendConnectionFailure(failure)) {
    _backendCircuit.recordConnectionFailure(ParseBackend.url, DateTime.now());
  }
}

/// 回退链：App 内解析失败时，若用户配置了自己的解析服务且链接属于
/// 已知平台分享页，自动转交解析服务再试一次，而不是直接报错。
/// 只转交已知平台域名——无扩展名播放列表（常内嵌凭据）永不外发。
/// 解析服务也失败时，抛回 App 内原始错误并附带说明，不掩盖原因。
/// [alreadyAttempted]：调用方已转交过（如 preferBackend 先走
/// 后端），不再重复转交，只把上次结果并入提示。
Future<ResolvedStream> resolveViaBackendOrThrow(
  String url,
  Object primaryError, {
  ParseDeadline? deadline,
  bool alreadyAttempted = false,
  String? priorBackendFailure,
}) async {
  // 串行回退共享调用方的总时限：主解析已耗尽时不再新开一份
  // 超时去打后端，直接抛原始错误。未传时后端自带 30s 总限。
  final budget = deadline ?? ParseDeadline(const Duration(seconds: 30));
  var attempted = alreadyAttempted;
  String? backendFailure = priorBackendFailure;
  var skippedByCircuit = false;
  if (!alreadyAttempted &&
      ParseBackend.configured &&
      looksLikeSocialShare(url) &&
      !budget.expired) {
    if (_backendCircuit.isOpen(ParseBackend.url, DateTime.now())) {
      skippedByCircuit = true;
    } else {
      attempted = true;
      try {
        final resolved =
            await const RemoteParserResolver().resolve(url, deadline: budget);
        _backendCircuit.recordSuccess();
        return resolved;
      } catch (e) {
        backendFailure = e is StreamSourceException ? e.message : '$e';
        if (isBackendConnectionFailure(backendFailure)) {
          _backendCircuit.recordConnectionFailure(
              ParseBackend.url, DateTime.now());
        }
      }
    }
  }
  if (primaryError is StreamSourceException) {
    if (skippedByCircuit) {
      throw StreamSourceException(
          '${primaryError.message}${S.tr('（解析服务连不上，已跳过转交；请检查服务是否在运行。）')}');
    }
    if (attempted) {
      throw StreamSourceException(
          '${primaryError.message}${backendFailureUserNote(backendFailure)}');
    }
    throw primaryError;
  }
  throw StreamSourceException('$primaryError');
}

/// 从一段粘贴文本里截出第一个 http(s) 网址。各平台「分享」复制出来的
/// 文案常带着标题汉字和中文标点（如【标题】https://b23.tv/… 复制打开…），
/// 整段塞进地址栏会直接解析失败，这里只取网址本体：遇到空白、汉字、
/// 中文标点即停，并去掉尾部残留的 ASCII 标点。找不到网址时返回原文
/// （trim 后），交给后续校验给诚实报错。纯函数，可单测。
String extractFirstUrl(String text) {
  final m = RegExp(
    'https?://[^\\s<>"\'\\u4e00-\\u9fff\\u3000-\\u303f\\uff00-\\uffef]+',
  ).firstMatch(text);
  if (m == null) return text.trim();
  var url = m.group(0)!;
  while (url.isNotEmpty && '.,;:!?)]'.contains(url[url.length - 1])) {
    url = url.substring(0, url.length - 1);
  }
  return url;
}

/// 从解析服务 JSON 响应里提取播放头（顶层或 data 下的 "headers" 对象）。
/// 只收字符串键值对；没有就返回空表。纯函数，可单测。
Map<String, String> extractParserHeaders(String body) {
  try {
    final obj = jsonDecode(body);
    Map<dynamic, dynamic>? node;
    if (obj is Map) {
      final h = obj['headers'];
      final d = obj['data'];
      if (h is Map) node = h;
      if (node == null && d is Map && d['headers'] is Map) {
        node = d['headers'] as Map;
      }
    }
    if (node == null) return const {};
    final out = <String, String>{};
    node.forEach((k, v) {
      if (v is String && v.isNotEmpty) out['$k'] = v;
    });
    return out;
  } catch (_) {
    return const {};
  }
}

/// 解析器注册表：UI 只依赖这里，不认识具体实现类。
class StreamResolvers {
  static const m3u = M3uStreamResolver();
  static const platform = PlatformStreamResolver();
  static const cloudDisk = CloudDiskStreamResolver();
  static const bilibili = BilibiliResolver();
  static const youtube = YoutubeResolver();
  static const douyin = DouyinResolver();
  static const webShare = WebShareResolver();
  static const wechatChannels = WechatChannelsResolver();
  static const remote = RemoteParserResolver();

  /// detect 优先级：M3U → 平台直链/Vimeo → 网盘直链 → B站/YouTube/抖音
  /// （App 内直解，优先于解析服务：本机能解的就不发去任何第三方）→
  /// 通用平台分享页（App 内 WebView 提取）→ 解析服务。
  /// App 内解析失败时各解析器内部还会自动转交解析服务（回退链）。
  static const all = <StreamResolver>[
    m3u,
    platform,
    cloudDisk,
    bilibili,
    youtube,
    douyin,
    wechatChannels,
    webShare,
    remote
  ];

  /// 按分段索引取解析器（0=M3U 1=流媒体 2=网盘）。
  static StreamResolver byIndex(int index) {
    if (index >= 0 && index < all.length) return all[index];
    return m3u;
  }

  /// 自动识别：交给第一个声明能处理的解析器。
  static StreamResolver? detect(String url) {
    for (final r in all) {
      if (r.canHandle(url)) return r;
    }
    return null;
  }
}


/// 解析服务 JSON 是否自报失败（code 非 0/200、success=false）。
bool parserBodyIndicatesError(String body) {
  try {
    final obj = jsonDecode(body.trim());
    if (obj is Map) {
      if (obj['success'] == false) return true;
      final code = obj['code'];
      if (code is num && code != 0 && code != 200) return true;
      if (code is String) {
        final n = int.tryParse(code);
        if (n != null && n != 0 && n != 200) return true;
      }
    }
  } catch (_) {}
  return false;
}


/// 红果短剧链接识别（仅用于诚实拒绝）：广告模式闭源平台，
/// 与番茄同类，永不解析、不绕广告/加密。
bool isHongguoUrl(String url) {
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  return host == 'novelquickapp.com' ||
      host.endsWith('.novelquickapp.com') ||
      host == 'hongguoduanju.com' ||
      host.endsWith('.hongguoduanju.com');
}
