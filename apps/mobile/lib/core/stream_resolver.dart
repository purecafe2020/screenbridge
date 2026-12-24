import 'dart:async';

import 'package:http/http.dart' as http;

import 'bilibili_resolver.dart';
import 'douyin_resolver.dart';
import 'hls_playlist.dart' show decodePlaylistBytes;
import 'hls_recorder.dart';
import 'playback_probe.dart' show installEgressProxyOverride;
import '../core/l10n.dart';
import 'parse_limits.dart';
import 'web_share_resolver.dart';
import 'wechat_channels_resolver.dart';
import 'youtube_resolver.dart';

/// 一条链接解析后的结果：可播放地址 + 可选频道列表。
///
/// - HLS 单流：channels 里一条 url 为空的占位，播放时用原始地址（沿用现有约定）。
/// - IPTV 列表：channels 是解析出的多条频道。
/// - 平台/网盘直链：channels 里一条带真实直链的频道。
class ResolvedStream {
  const ResolvedStream(
      {required this.channels, this.sourceUrl = '', this.diagnostics = ''});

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
      final charset =
          RegExp(r'charset\s*=\s*"?([^";\s]+)"?', caseSensitive: false)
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
    return isDirectMediaUrl(url) ||
        u.contains('vimeo.com') ||
        isHongguoUrl(url);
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
  bool canHandle(String url) =>
      isDirectMediaUrl(url) || looksLikeCloudShare(url);

  @override
  Future<ResolvedStream> resolve(String url) async {
    if (!isDirectMediaUrl(url)) {
      throw StreamSourceException(
          S.tr('这不是可播放直链。可在网盘里对文件获取 m3u8 / mp4 直链再粘贴播放。'));
    }
    return ResolvedStream(
      channels: [StreamChannel(name: S.tr('网盘直链'), url: url)],
      sourceUrl: url,
    );
  }
}

/// 网盘域名启发：仅用于把网盘分享页路由给网盘解析器给
/// 取直链引导，不参与实际解析。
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

  /// detect 优先级：M3U → 平台直链/Vimeo → 网盘直链 → B站/YouTube/抖音
  /// （App 内直解）→ 通用平台分享页（App 内 WebView 提取）。
  /// 全部解析都在本机完成，不转交任何自建/第三方解析服务；
  /// 解析失败如实报错并给可执行出路。
  static const all = <StreamResolver>[
    m3u,
    platform,
    cloudDisk,
    bilibili,
    youtube,
    douyin,
    wechatChannels,
    webShare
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

/// 红果短剧链接识别（仅用于诚实拒绝）：广告模式闭源平台，
/// 与番茄同类，永不解析、不绕广告/加密。
bool isHongguoUrl(String url) {
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  return host == 'novelquickapp.com' ||
      host.endsWith('.novelquickapp.com') ||
      host == 'hongguoduanju.com' ||
      host.endsWith('.hongguoduanju.com');
}
