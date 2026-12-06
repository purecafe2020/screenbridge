import 'package:http/http.dart' as http;

import 'hls_recorder.dart';
import '../core/l10n.dart';

/// 一条链接解析后的结果：可播放地址 + 可选频道列表。
///
/// - HLS 单流：channels 里一条 url 为空的占位，播放时用原始地址（沿用现有约定）。
/// - IPTV 列表：channels 是解析出的多条频道。
/// - 平台/网盘直链：channels 里一条带真实直链的频道。
class ResolvedStream {
  const ResolvedStream({required this.channels, this.sourceUrl = ''});

  final List<StreamChannel> channels;
  final String sourceUrl;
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

/// 判断一条链接是否是可直接播放的媒体直链。
bool isDirectMediaUrl(String url) {
  final path = url.split('?').first.split('#').first.toLowerCase();
  return path.endsWith('.m3u8') ||
      path.endsWith('.m3u') ||
      path.endsWith('.mp4') ||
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
    return u.contains('#extm3u') || u.contains('.m3u8') || u.contains('.m3u');
  }

  @override
  Future<ResolvedStream> resolve(String url) async {
    final body = await _httpGet(url);
    final channels = parseM3u(body, url);
    return ResolvedStream(channels: channels, sourceUrl: url);
  }

  static Future<String> _httpGet(String url) async {
    final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException('HTTP ${res.statusCode}');
    }
    return res.body;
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
    return isDirectMediaUrl(url) || u.contains('vimeo.com');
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
    if (!isDirectMediaUrl(url)) {
      throw StreamSourceException(
        S.tr('这不是可播放直链。请在平台自己的下载/导出功能里拿到 m3u8 或 mp4 地址再粘贴；分享页链接无法直接播放。'),
      );
    }
    return ResolvedStream(
      channels: [StreamChannel(name: S.tr('平台直链'), url: url)],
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
  bool canHandle(String url) => isDirectMediaUrl(url);

  @override
  Future<ResolvedStream> resolve(String url) async {
    if (!isDirectMediaUrl(url)) {
      throw StreamSourceException(
        S.tr('这不是可播放直链。请在网盘里对文件获取 m3u8 / mp4 直链再粘贴；普通分享页链接需要先转成直链。')
      );
    }
    return ResolvedStream(
      channels: [StreamChannel(name: S.tr('网盘直链'), url: url)],
      sourceUrl: url,
    );
  }
}

/// 解析器注册表：UI 只依赖这里，不认识具体实现类。
class StreamResolvers {
  static const m3u = M3uStreamResolver();
  static const platform = PlatformStreamResolver();
  static const cloudDisk = CloudDiskStreamResolver();

  static const all = <StreamResolver>[m3u, platform, cloudDisk];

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
