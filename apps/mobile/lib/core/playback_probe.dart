import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';

import 'hls_playlist.dart' show HlsSourceSelection, selectHlsSource;

/// 播放探针 + 自动修复阶梯（2026-12-13 用户批准）。
///
/// 探针：播放前对用户自己解析出的地址做 Range 首字节请求，
/// 分类内容形态（HLS 清单/MP4/HTML 错误页/未知），结果喂给
/// 播放器选项选择，让第一次尝试就对。只探用户主动解析的
/// 地址，不探本地文件/本机代理，不绕 DRM/付费墙。
///
/// 修复阶梯：播放失败时分类 mpv 错误，自动换修正选项重试，
/// 最多 3 次，每次状态栏如实说明在试什么。

enum ProbeContentKind { hlsPlaylist, mp4, ts, flv, htmlError, forbidden, notFound, rateLimited, serverError, unknown, unreachable }

class PlaybackProbeResult {
  const PlaybackProbeResult({
    required this.kind,
    required this.statusCode,
    required this.finalHost,
    this.contentType = '',
    this.proxyUsed = false,
    this.proxyDescription = 'none',
  });
  final ProbeContentKind kind;
  final int statusCode;
  final String finalHost;
  final String contentType;

  /// 本次探针是否与 mpv 同路走了系统代理（出口一致性，
  /// 见 [playbackProxyUrl]）。诊断必须如实呈现：探针直连
  /// 能通、mpv 经代理被拒时，旧实现会误判成播放器问题。
  final bool proxyUsed;

  /// 代理来源:主机（不含完整地址/凭据），与播放器
  /// lastProxyDescription 同格式。
  final String proxyDescription;

  /// 探针结论是否要求强制 HLS demuxer（内容是清单但地址
  /// 无 .m3u8 扩展名时 ffmpeg 会误探）。
  bool get forceHlsDemuxer => kind == ProbeContentKind.hlsPlaylist;

  String get summary => switch (kind) {
        ProbeContentKind.hlsPlaylist => 'HLS清单 HTTP $statusCode',
        ProbeContentKind.mp4 => 'MP4 HTTP $statusCode',
        ProbeContentKind.ts => 'TS HTTP $statusCode',
        ProbeContentKind.flv => 'FLV HTTP $statusCode',
        ProbeContentKind.htmlError => 'HTML错误页 HTTP $statusCode',
        ProbeContentKind.forbidden => '被拒绝 HTTP $statusCode',
        ProbeContentKind.notFound => '地址失效 HTTP $statusCode',
        ProbeContentKind.rateLimited => '限流 HTTP $statusCode',
        ProbeContentKind.serverError => '服务器错误 HTTP $statusCode',
        ProbeContentKind.unknown => '未知形态 HTTP $statusCode',
        ProbeContentKind.unreachable => '探针不可达',
      } +
      (proxyUsed ? '（经系统代理 $proxyDescription）' : '（直连）');
}

/// 内容分类（纯函数）：状态码 + Content-Type + 首字节。
ProbeContentKind classifyProbeContent({
  required int statusCode,
  required String contentType,
  required List<int> head,
}) {
  if (statusCode == 401 || statusCode == 403) {
    return ProbeContentKind.forbidden;
  }
  if (statusCode == 404 || statusCode == 410) {
    return ProbeContentKind.notFound;
  }
  if (statusCode == 429) return ProbeContentKind.rateLimited;
  if (statusCode >= 500) return ProbeContentKind.serverError;
  if (statusCode < 200 || statusCode >= 400) {
    return ProbeContentKind.htmlError;
  }
  final text = utf8
      .decode(head.take(512).toList(), allowMalformed: true)
      .trimLeft()
      .toLowerCase();
  if (text.startsWith('#extm3u')) return ProbeContentKind.hlsPlaylist;
  if (text.startsWith('<!doctype html') || text.startsWith('<html') ||
      text.startsWith('{') || text.startsWith('<?xml')) {
    return ProbeContentKind.htmlError;
  }
  if (head.length >= 3 && head[0] == 0x46 && head[1] == 0x4C && head[2] == 0x56) {
    return ProbeContentKind.flv;
  }
  // MP4 ftyp box 在偏移 4
  if (head.length >= 8 && String.fromCharCodes(head.sublist(4, 8)) == 'ftyp') {
    return ProbeContentKind.mp4;
  }
  // MPEG-TS 同步字节 0x47 须在 188 周期复现，单个 'G' 不算。
  if (head.length > 188 && head.first == 0x47 && head[188] == 0x47) {
    return ProbeContentKind.ts;
  }
  final ct = contentType.toLowerCase();
  if (ct.contains('mpegurl') || ct.contains('x-mpegurl')) {
    return ProbeContentKind.hlsPlaylist;
  }
  if (ct.contains('video/mp4')) return ProbeContentKind.mp4;
  if (ct.contains('text/html')) return ProbeContentKind.htmlError;
  return ProbeContentKind.unknown;
}

/// 是否值得探针（纯函数）：只探 http(s) 非本机地址。
bool shouldProbePlaybackUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  final host = uri.host.toLowerCase();
  return host.isNotEmpty && host != '127.0.0.1' && host != 'localhost';
}

/// 执行探针：Range 首 4KB，手动跟随跳转（记录最终主机），
/// 超时/失败返回 unreachable，绝不拖垮播放。
///
/// 出口一致性（缺陷 8）：探针与 mpv 共用 [playbackProxyUrl]
/// 决策——mpv 会喂 http-proxy 时探针也经同一代理发请求，
/// mpv 直连（国内 CDN / noProxy / minimalHeaders 形态）时
/// 探针也直连。决策按初始地址定一次、跳转全程同路，与
/// mpv 播放器级 http-proxy 语义一致。[variant] 必须与随后
/// 播放用的形态一致，调用方换形态重试时探针也要换。
/// [proxyDetector]/[clientFactory] 仅供测试注入。
Future<PlaybackProbeResult> probePlaybackUrl(String url,
    {Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 4),
    PlaybackVariant variant = PlaybackVariant.normal,
    Future<ProxyInfo?> Function()? proxyDetector,
    http.Client Function(String? proxyUrl)? clientFactory}) async {
  if (!shouldProbePlaybackUrl(url)) {
    return const PlaybackProbeResult(
        kind: ProbeContentKind.unknown, statusCode: 0, finalHost: '');
  }
  final proxyInfo = await (proxyDetector ?? detectSystemProxyCached)();
  final proxyUrl =
      playbackProxyUrl(url: url, variant: variant, proxy: proxyInfo);
  final proxyDescription =
      describePlaybackProxy(proxyInfo, used: proxyUrl != null);
  final client = (clientFactory ?? probeHttpClient)(proxyUrl);
  try {
    var current = Uri.parse(url.trim());
    for (var hop = 0; hop <= 5; hop++) {
      final req = http.Request('GET', current)
        ..followRedirects = false
        ..headers.addAll({...?headers, 'Range': 'bytes=0-4095'});
      final res = await client.send(req).timeout(timeout);
      final loc = res.headers['location'];
      if (res.statusCode >= 300 &&
          res.statusCode < 400 &&
          loc != null &&
          loc.isNotEmpty &&
          hop < 5) {
        await res.stream.drain<void>().timeout(timeout, onTimeout: () {});
        current = current.resolve(loc);
        continue;
      }
      final head = <int>[];
      await for (final chunk in res.stream.timeout(timeout)) {
        head.addAll(chunk.take(8192 - head.length));
        if (head.length >= 4096) break;
      }
      final ct = res.headers['content-type'] ?? '';
      return PlaybackProbeResult(
        kind: classifyProbeContent(
            statusCode: res.statusCode, contentType: ct, head: head),
        statusCode: res.statusCode,
        finalHost: current.host,
        contentType: ct,
        proxyUsed: proxyUrl != null,
        proxyDescription: proxyDescription,
      );
    }
    return PlaybackProbeResult(
        kind: ProbeContentKind.unknown,
        statusCode: 0,
        finalHost: current.host,
        proxyUsed: proxyUrl != null,
        proxyDescription: proxyDescription);
  } catch (_) {
    return PlaybackProbeResult(
        kind: ProbeContentKind.unreachable,
        statusCode: 0,
        finalHost: Uri.tryParse(url)?.host ?? '',
        proxyUsed: proxyUrl != null,
        proxyDescription: proxyDescription);
  } finally {
    client.close();
  }
}

/// mpv 失败分类（纯函数，输入错误原文+日志行拼接）。
enum MpvFailureKind {
  unsafePlaylist,
  unknownLavfFormat,
  avformatOpen,
  fileCache,
  tlsCert,
  http403,
  formatUnrecognized,

  /// Windows 硬件解码 EGL 互操作失败（dxva2-egl 建不出
  /// EGL surface，X 真机 2026-12-14）：画面黑屏但流本身
  /// 没问题，关硬件解码软解重试。
  eglSurface,
  other,
}

MpvFailureKind classifyMpvFailure(String text) {
  final e = text.toLowerCase();
  if (e.contains('failed to create egl') ||
      e.contains('dxva2-egl') ||
      e.contains('egl surface')) {
    return MpvFailureKind.eglSurface;
  }
  if (e.contains('potentially unsafe') || e.contains('load-unsafe-playlists')) {
    return MpvFailureKind.unsafePlaylist;
  }
  if (e.contains('unknown lavf format')) {
    return MpvFailureKind.unknownLavfFormat;
  }
  if (e.contains('failed to create file cache')) {
    return MpvFailureKind.fileCache;
  }
  // 具体原因先于通用 avformat_open_input 包装（审计：403/TLS
  // 曾被 avformatOpen 遮蔽，修复阶梯走错路）。
  // 与 isTlsCertError 同一窄判定：裸 handshake 不进
  // tlsRetry 阶梯（跳过校验救不了网络掐断）。
  if (isTlsCertError(text)) {
    return MpvFailureKind.tlsCert;
  }
  if (e.contains('http error 403') ||
      e.contains('403 forbidden') ||
      e.contains('error 403')) {
    return MpvFailureKind.http403;
  }
  // format 具体原因先于 avformat_open_input 包装：真机抖音
  // 日志两者同现，旧顺序误判 avformatOpen，阶梯去强制 HLS
  // demuxer 开 MP4，无效重试一轮又一轮。
  if (e.contains('failed to recognize file format') ||
      e.contains('error reading header')) {
    return MpvFailureKind.formatUnrecognized;
  }
  if (e.contains('avformat_open_input')) return MpvFailureKind.avformatOpen;
  return MpvFailureKind.other;
}

/// 修复动作：每种失败对应修正选项重试。
enum RepairAction {
  /// 放行清单跨主机地址后重试。
  unsafePlaylists,

  /// 强制 HLS demuxer（清单被误探）后重试。
  forceHlsDemuxer,

  /// 清除 demuxer 强制（reset-on-next-file 语义）后重试。
  clearDemuxer,

  /// 关磁盘缓存（内存缓存）后重试。
  cacheOff,

  /// 仅本次跳过证书校验重试。
  tlsRetry,

  /// 换请求形态（去代理/极简头）重试。
  variantRetry,

  /// 关闭硬件解码（软解）重试：EGL/dxva2 互操作失败专用。
  hwdecOff,

  /// 本地 range-proxy 中转重试：探针（Dart）通、mpv 打
  /// 不开时（TLS 指纹/开放 Range 被拒），mpv 连 loopback
  /// 代理、Dart 负责上游有界 Range 拉取。仅单文件流。
  rangeProxyRetry,

  /// 重新解析/转交后端。
  reResolve,
}

/// 阶梯决策（纯函数）：按失败类别给下一动作，已试过或
/// 超过 [maxAttempts] 返回 null（诚实放弃并报诊断）。
RepairAction? nextRepairAction(
  MpvFailureKind kind, {
  required Set<RepairAction> tried,
  required int attempts,
  int maxAttempts = 4,
}) {
  if (attempts >= maxAttempts) return null;
  final ladder = switch (kind) {
    MpvFailureKind.unsafePlaylist => const [
        RepairAction.unsafePlaylists,
        RepairAction.reResolve,
      ],
    MpvFailureKind.unknownLavfFormat => const [
        RepairAction.clearDemuxer,
        RepairAction.forceHlsDemuxer,
        RepairAction.reResolve,
      ],
    MpvFailureKind.avformatOpen => const [
        RepairAction.forceHlsDemuxer,
        RepairAction.cacheOff,
        RepairAction.rangeProxyRetry,
        RepairAction.reResolve,
      ],
    MpvFailureKind.fileCache => const [
        RepairAction.cacheOff,
        RepairAction.reResolve,
      ],
    MpvFailureKind.tlsCert => const [
        RepairAction.tlsRetry,
        RepairAction.reResolve,
      ],
    MpvFailureKind.http403 => const [
        RepairAction.variantRetry,
        RepairAction.rangeProxyRetry,
        RepairAction.reResolve,
      ],
    // 格式识别失败多为落点拒发/头形态问题（探针 MP4、
    // mpv 打不开）：换请求形态一次就够，强制 HLS 开 MP4
    // 是无效重试，不再进阶梯。
    MpvFailureKind.formatUnrecognized => const [
        RepairAction.variantRetry,
        RepairAction.rangeProxyRetry,
        RepairAction.reResolve,
      ],
    MpvFailureKind.eglSurface => const [
        RepairAction.hwdecOff,
        RepairAction.reResolve,
      ],
    MpvFailureKind.other => const [
        RepairAction.rangeProxyRetry,
        RepairAction.reResolve,
      ],
  };
  for (final action in ladder) {
    if (!tried.contains(action)) return action;
  }
  return null;
}

/// 播放器选项覆盖（修复阶梯/探针结论喂入）。
class PlaybackOptionOverrides {
  const PlaybackOptionOverrides({
    this.forceHlsDemuxer,
    this.cacheOnDisk,
    this.loadUnsafePlaylists,
    this.hwdecOff,
    this.useRangeProxy,
  });
  final bool? forceHlsDemuxer;
  final bool? cacheOnDisk;
  final bool? loadUnsafePlaylists;

  /// true 时本次播放关硬件解码（EGL 失败修复阶梯）。
  final bool? hwdecOff;

  /// true 时单文件流走本地 range-proxy 中转（探针通、
  /// mpv 打不开的兜底）；HLS 清单不中转（清单改写未做）。
  final bool? useRangeProxy;

  PlaybackOptionOverrides merge(PlaybackOptionOverrides other) =>
      PlaybackOptionOverrides(
        forceHlsDemuxer: other.forceHlsDemuxer ?? forceHlsDemuxer,
        cacheOnDisk: other.cacheOnDisk ?? cacheOnDisk,
        loadUnsafePlaylists: other.loadUnsafePlaylists ?? loadUnsafePlaylists,
        hwdecOff: other.hwdecOff ?? hwdecOff,
        useRangeProxy: other.useRangeProxy ?? useRangeProxy,
      );
}

// ————————————————————————————————————————————————
// 播放出口（代理）决策：mpv http-proxy 与探针共用同一份。
//
// 原先这套逻辑只在 stream_player.dart 里，探针走 Dart
// 默认直连：海外 CDN 在需代理的网络下探针不可达、mpv
// 却能播（或反过来探针能通、mpv 经代理出口被 CDN 拒），
// 诊断结论与真实播放出口对不上（缺陷 8）。决策函数下沉
// 到本文件（stream_player 反向 import 并 re-export 保持
// 旧 API），两条路从此同源：同一地址、同一形态、同一
// 检测到的系统代理，得出同一出口。
// ————————————————————————————————————————————————

/// 播放请求形态：403 恢复时依次换形态重试。
enum PlaybackVariant {
  /// 正常：系统代理（如有）+ 频道全部播放头。
  normal,

  /// 不走系统代理，与 Dart 直连探测同路。
  noProxy,

  /// 不走代理 + 只留 UA 的极简头。
  minimalHeaders,
}

/// 国内 CDN 主机后缀：这些主机直连已验证可播（抖音/B站/
/// 腾讯/快手/微博/小红书等），系统代理只会帮倒忙。
const List<String> domesticCdnHostSuffixes = [
  'douyin.com',
  'iesdouyin.com',
  'bytedance.com',
  'bytecdn.cn',
  'douyinvod.com',
  'douyinpic.com',
  'snssdk.com',
  'toutiao.com',
  'bilibili.com',
  'bilivideo.com',
  'biliimg.com',
  'hdslb.com',
  'qq.com',
  'qpic.cn',
  'gtimg.cn',
  'weixin.qq.com',
  'kuaishou.com',
  'gifshow.com',
  'kwimgs.com',
  'yximgs.com',
  'weibo.com',
  'weibo.cn',
  'sinaimg.cn',
  'xiaohongshu.com',
  'xhscdn.com',
  'ixigua.com',
  'xigua.com',
  'acfun.cn',
  'mgtv.com',
  'youku.com',
  'iqiyi.com',
  'qiyi.com',
  'v.qq.com',
  'xuexi.cn',
  'cctv.com',
  'cntv.cn',
  'pipix.com',
  'yangshipin.cn',
  'b23.tv',
  'xhslink.com',
  'tencent.com',
  'pan.baidu.com',
  'alipan.com',
  'quark.cn',
  'xunlei.com',
];

/// 主机是否国内 CDN（纯函数，后缀匹配）。
bool isDomesticCdnHost(String host) {
  var h = host.toLowerCase().trim();
  if (h.endsWith('.')) h = h.substring(0, h.length - 1);
  if (h.isEmpty) return false;
  // .cn 顶级域整体直连：国内站点/CDN 走系统代理出口只会
  // 绕远或被拒。仅认真正的 .cn 结尾（evil.cn.com 不算），
  // 且不影响上面显式后缀表（.com 国内 CDN 仍靠表）。
  if (h.endsWith('.cn')) return true;
  return domesticCdnHostSuffixes
      .any((suffix) => h == suffix || h.endsWith('.$suffix'));
}

/// 是否 TLS 证书校验类错误（纯函数，唯一实现）：只有明确
/// 的证书校验失败才算——UI 据此决定是否做「仅本次跳过
/// 证书校验」兜底。裸 handshake/failed/ssl connect error
/// 多为网络掐断/代理问题，跳过校验救不了且会掩盖真因，
/// 绝不能据此自动 tls-verify=no（P1 审计）。
bool isTlsCertError(String error) {
  final e = error.toLowerCase();
  if (e.contains('failed to recognize file format') ||
      e.contains('error reading header')) {
    return false;
  }
  const markers = [
    'certificate verify failed',
    'certificate verification failed',
    'certificate verification',
    'cert_verify_failed',
    'cert verify failed',
    'ssl certificate problem',
    'unable to get local issuer certificate',
    'unable to verify the first certificate',
    'self-signed certificate',
    'self signed certificate',
    'certificate has expired',
    'certificate expired',
    'certificate_unknown',
    'unknown ca',
    'bad certificate',
    'certificate is not trusted',
    'untrusted certificate',
    'invalid certificate',
    'certificate name mismatch',
    'hostname mismatch',
  ];
  if (markers.any(e.contains)) return true;
  // certificate + 校验语义同现才算；单独出现 certificate
  // （如日志提到证书文件路径）不算。
  return e.contains('certificate') &&
      (e.contains('verif') ||
          e.contains('expired') ||
          e.contains('untrusted') ||
          e.contains('self-signed') ||
          e.contains('self signed'));
}

/// 是否给这次播放喂系统代理（纯函数）：仅正常形态 + 有代理
/// + 海外主机。国内主机与本机代理地址永远直连。
bool shouldUseSystemProxy({
  required String url,
  required PlaybackVariant variant,
  required bool hasProxy,
  List<String> bypassPatterns = const [],
}) {
  if (!hasProxy || variant != PlaybackVariant.normal) return false;
  final host = Uri.tryParse(url)?.host ?? '';
  if (host.isEmpty || host == '127.0.0.1' || host == 'localhost') {
    return false;
  }
  if (isPrivateOrLocalHost(host)) return false;
  if (matchesNoProxy(host, bypassPatterns)) return false;
  return !isDomesticCdnHost(host);
}

/// 解析 NO_PROXY / ProxyOverride 名单（纯函数）：逗号或
/// 分号分隔（Windows ProxyOverride 用分号，含 <local>），
/// 去空白/端口/前导点后小写；<local> 展开为单标签主机
/// 语义由 isPrivateOrLocalHost 已覆盖，这里保留原样匹配。
List<String> parseNoProxyPatterns(String? raw) {
  if (raw == null || raw.trim().isEmpty) return const [];
  final out = <String>[];
  for (final part in raw.split(RegExp(r'[,;]'))) {
    var v = part.trim().toLowerCase();
    if (v.isEmpty) continue;
    if (v == '<local>') {
      out.add(v);
      continue;
    }
    // host:port 形态去掉端口（IPv6 带括号时不动）
    if (!v.startsWith('[')) {
      final colon = v.lastIndexOf(':');
      if (colon > 0 && int.tryParse(v.substring(colon + 1)) != null) {
        v = v.substring(0, colon);
      }
    }
    if (v.startsWith('*.')) v = v.substring(2);
    if (v.startsWith('.')) v = v.substring(1);
    if (v.endsWith('.')) v = v.substring(0, v.length - 1);
    if (v.isNotEmpty && !out.contains(v)) out.add(v);
  }
  return out;
}

/// 主机是否命中 NO_PROXY 名单（纯函数）：* 全绕过；
/// 模式按后缀匹配（example.com 命中 a.example.com）；
/// IPv4 CIDR（10.0.0.0/8）按网段匹配；<local> 命中
/// 单标签/私网主机。
bool matchesNoProxy(String host, List<String> patterns) {
  if (patterns.isEmpty) return false;
  var h = host.toLowerCase().trim();
  if (h.startsWith('[') && h.endsWith(']')) h = h.substring(1, h.length - 1);
  if (h.endsWith('.')) h = h.substring(0, h.length - 1);
  for (final raw in patterns) {
    final p = raw.toLowerCase();
    if (p == '*') return true;
    if (p == '<local>') {
      if (isPrivateOrLocalHost(h)) return true;
      continue;
    }
    if (p.contains('/')) {
      if (_ipv4InCidr(h, p)) return true;
      continue;
    }
    if (h == p || h.endsWith('.$p')) return true;
  }
  return false;
}

bool _ipv4InCidr(String host, String cidr) {
  final slash = cidr.indexOf('/');
  final bits = int.tryParse(cidr.substring(slash + 1));
  if (bits == null || bits < 0 || bits > 32) return false;
  int? toInt(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4) return null;
    var v = 0;
    for (final part in parts) {
      final n = int.tryParse(part);
      if (n == null || n < 0 || n > 255) return null;
      v = (v << 8) | n;
    }
    return v;
  }

  final ip = toInt(host);
  final net = toInt(cidr.substring(0, slash));
  if (ip == null || net == null) return false;
  if (bits == 0) return true;
  final mask = (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF;
  return (ip & mask) == (net & mask);
}

/// 代理信息：规范化后的 URL + 来源（env/registry，诊断用）。
class ProxyInfo {
  const ProxyInfo(this.url, this.source, {this.bypassPatterns = const []});
  final String url;
  final String source;

  /// NO_PROXY / Windows ProxyOverride 绕过名单（小写模式）。
  final List<String> bypassPatterns;
}

/// 唯一的出口决策（纯函数）：返回这次请求应走的代理 URL，
/// null = 直连。mpv 的 http-proxy 与探针的 HTTP client
/// 都必须经这里，不许各自再判一遍。
String? playbackProxyUrl({
  required String url,
  required PlaybackVariant variant,
  required ProxyInfo? proxy,
}) {
  if (!shouldUseSystemProxy(
      url: url,
      variant: variant,
      hasProxy: proxy != null,
      bypassPatterns: proxy?.bypassPatterns ?? const [])) {
    return null;
  }
  return proxy!.url;
}

/// 解析版出口决策：检测系统代理（全进程缓存，探针与播放器
/// 共用同一检测结果）后套 [playbackProxyUrl]。
Future<String?> resolvePlaybackProxy(String url,
    {PlaybackVariant variant = PlaybackVariant.normal,
    Future<ProxyInfo?> Function()? proxyDetector}) async {
  final info = await (proxyDetector ?? detectSystemProxyCached)();
  return playbackProxyUrl(url: url, variant: variant, proxy: info);
}

/// 代理诊断描述（纯函数）：来源:主机，未用时标 bypassed；
/// 不含完整地址与凭据。播放器与探针同格式。
String describePlaybackProxy(ProxyInfo? info, {required bool used}) {
  if (info == null) return 'none';
  return '${info.source}:${Uri.tryParse(info.url)?.host ?? '?'}'
      '${used ? '' : '(bypassed)'}';
}

/// dart:io findProxy 指令（纯函数）：无代理/坏地址 = DIRECT，
/// 否则 PROXY host:port（端口缺省按 scheme 补 80/443）。
String dartProxyDirective(String? proxyUrl) {
  if (proxyUrl == null || proxyUrl.trim().isEmpty) return 'DIRECT';
  final uri = Uri.tryParse(proxyUrl.trim());
  if (uri == null || uri.host.isEmpty) return 'DIRECT';
  final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
  return 'PROXY ${uri.host}:$port';
}

/// 按出口决策建探针 HTTP client：[proxyUrl] 非空时经该
/// 代理（与 mpv http-proxy 同一地址），为空直连。
/// 注：dart:io 的 PROXY 指令是明文连代理再 CONNECT，
/// https scheme 的代理地址同样按 host:port 连接（与多数
/// 本地代理工具的实际监听形态一致）；代理凭据经
/// addProxyCredentials 传递，不进 URL 拼接。
http.Client probeHttpClient(String? proxyUrl) {
  final inner = HttpClient()
    ..findProxy = (_) => dartProxyDirective(proxyUrl);
  final uri = proxyUrl == null ? null : Uri.tryParse(proxyUrl);
  if (uri != null && uri.userInfo.isNotEmpty) {
    final parts = uri.userInfo.split(':');
    inner.addProxyCredentials(
      uri.host,
      uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80),
      '',
      HttpClientBasicCredentials(
        Uri.decodeComponent(parts.first),
        parts.length > 1 ? Uri.decodeComponent(parts.sublist(1).join(':')) : '',
      ),
    );
  }
  return IOClient(inner);
}

/// 规范化 mpv http-proxy（纯函数）：mpv/ffmpeg 只认
/// http/https 代理；socks 等 scheme 喂进去会让请求畸形
/// （表现为 403/打不开），直接不用。校验 host 存在。
String? normalizeMpvProxy(String? raw) {
  if (raw == null) return null;
  final v = raw.trim();
  if (v.isEmpty) return null;
  final withScheme = v.contains('://') ? v : 'http://$v';
  final uri = Uri.tryParse(withScheme);
  if (uri == null || uri.host.isEmpty) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  return withScheme;
}

/// 从环境变量解析代理（纯函数）：HTTPS_PROXY 优先，
/// 其次 https_proxy / ALL_PROXY / all_proxy / HTTP_PROXY。
/// 无 scheme 时补 http://（mpv http-proxy 要求完整 URL）。
String? parseProxyFromEnv(Map<String, String> env) {
  for (final key in [
    'HTTPS_PROXY',
    'https_proxy',
    'ALL_PROXY',
    'all_proxy',
    'HTTP_PROXY',
    'http_proxy',
  ]) {
    final v = env[key]?.trim() ?? '';
    if (v.isEmpty) continue;
    final normalized = normalizeMpvProxy(v);
    if (normalized != null) return normalized;
  }
  return null;
}

/// 解析 Windows 系统代理 ProxyServer 注册表值（纯函数）：
/// 形态一 `127.0.0.1:7890`；形态二
/// `http=127.0.0.1:7890;https=127.0.0.1:7890`（取 https 段）。
String? parseWindowsProxyServer(String raw) {
  final v = raw.trim();
  if (v.isEmpty) return null;
  if (!v.contains('=')) {
    return normalizeMpvProxy(v);
  }
  String? fallback;
  for (final part in v.split(';')) {
    final kv = part.split('=');
    if (kv.length != 2) continue;
    final host = kv[1].trim();
    if (host.isEmpty) continue;
    final url = normalizeMpvProxy(host);
    if (url == null) continue;
    if (kv[0].trim().toLowerCase() == 'https') return url;
    fallback ??= url;
  }
  return fallback;
}

/// 私网/本机主机（纯函数）：自建网关、软路由等 LAN 地址
/// 永远直连，系统代理只会把局域网请求送出门。
bool isPrivateOrLocalHost(String host) {
  var h = host.toLowerCase().trim();
  if (h.startsWith('[') && h.endsWith(']')) h = h.substring(1, h.length - 1);
  if (h.endsWith('.')) h = h.substring(0, h.length - 1);
  if (h.isEmpty || h == 'localhost') return true;
  // IPv6：环回/未指定/链路本地 fe80::/10/ULA fc00::/7，
  // 及 IPv4-mapped 私网地址。
  if (h.contains(':')) {
    if (h == '::1' || h == '::') return true;
    final mapped = RegExp(r'^::ffff:(\d+\.\d+\.\d+\.\d+)$').firstMatch(h);
    if (mapped != null) return isPrivateOrLocalHost(mapped.group(1)!);
    final first = h.split(':').first;
    final head = int.tryParse(first, radix: 16) ?? 0;
    if (head >= 0xfe80 && head <= 0xfebf) return true; // fe80::/10
    if (head >= 0xfc00 && head <= 0xfdff) return true; // fc00::/7 ULA
    return false;
  }
  const localSuffixes = ['.local', '.lan', '.home.arpa', '.internal', '.home', '.intranet', '.corp'];
  if (localSuffixes.any(h.endsWith)) return true;
  final parts = h.split('.');
  if (parts.length == 1) return true; // 单标签主机名（nas/router）
  if (parts.length != 4) return false;
  final nums = parts.map(int.tryParse).toList();
  if (nums.any((n) => n == null || n < 0 || n > 255)) return false;
  final a = nums[0]!, b = nums[1]!;
  return a == 0 || // 0.0.0.0/8 本机网络
      a == 10 ||
      a == 127 ||
      (a == 100 && b >= 64 && b <= 127) || // CGNAT 100.64/10
      (a == 172 && b >= 16 && b <= 31) ||
      (a == 192 && b == 168) ||
      (a == 169 && b == 254);
}

/// 解析 reg query 的 ProxyEnable DWORD（纯函数）：输出形态
/// `ProxyEnable    REG_DWORD    0x1`，也可能是 0x00000001，
/// 旧的 contains('0x1') 对后者误判为未启用。
bool parseWindowsProxyEnable(String regOutput) {
  final m = RegExp(r'ProxyEnable\s+REG_DWORD\s+0x([0-9a-fA-F]+)')
      .firstMatch(regOutput);
  if (m == null) return false;
  return (int.tryParse(m.group(1)!, radix: 16) ?? 0) != 0;
}

/// 从 PAC 脚本文本提取首个 PROXY 指令（纯函数）：
/// `return "PROXY 127.0.0.1:7890; DIRECT"` 形态。只取
/// 静态首选，不执行 JS（FindProxyForURL 的条件逻辑不
/// 模拟，取不到就如实无代理）。
String? parsePacProxy(String pacText) {
  final m = RegExp(r'PROXY\s+([A-Za-z0-9._\-]+:\d+)').firstMatch(pacText);
  if (m == null) return null;
  return normalizeMpvProxy(m.group(1)!);
}

// ————————————————————————————————————————————————
// 解析出口：Dart HttpClient 默认只读环境变量、不读 Windows
// 注册表系统代理。mpv 喂了 http-proxy 能播，解析器直连
// 却在 TLS 握手被掐（真机 v0.24.2：7 客户端全
// HandshakeException、proxy=none）。全局 HttpOverrides
// 让所有 Dart HTTP（解析器/后端/下载/探针）与 mpv 共用
// 同一份出口决策：海外主机经系统代理，国内/LAN 直连。
// ————————————————————————————————————————————————

/// 手动代理校验结果：[url] 为规范化地址（null=无效），
/// [error] 为错误码（UI 映射文案）：empty/scheme/host/port/path/format。
typedef ManualProxyParse = ({String? url, String? error});

/// 校验并规范化用户手填代理（纯函数）。接受形态：
/// `127.0.0.1:7890`、`http://127.0.0.1:7890`、
/// `user:pass@127.0.0.1:7890`、`[::1]:7890`。
/// 只认 http/https（mpv http-proxy 不认 socks，填了也播不了，
/// 如实拒绝而不是存下来假装生效）；必须带端口；不接受
/// 路径/查询（代理地址不是网页地址）。不做任何端口探测——
/// 地址由用户明确填写，我们不扫描本机端口。
ManualProxyParse parseManualProxy(String raw) {
  final v = raw.trim();
  if (v.isEmpty) return (url: null, error: 'empty');
  if (v.contains(RegExp(r'\s'))) return (url: null, error: 'format');
  final withScheme = v.contains('://') ? v : 'http://$v';
  final uri = Uri.tryParse(withScheme);
  if (uri == null) return (url: null, error: 'format');
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    return (url: null, error: 'scheme');
  }
  if (uri.host.isEmpty) return (url: null, error: 'host');
  if (!RegExp(r'^[A-Za-z0-9._\-]+$').hasMatch(uri.host) &&
      !uri.host.contains(':')) {
    return (url: null, error: 'host');
  }
  if (!uri.hasPort || uri.port < 1 || uri.port > 65535) {
    return (url: null, error: 'port');
  }
  if ((uri.path.isNotEmpty && uri.path != '/') ||
      uri.hasQuery ||
      uri.hasFragment) {
    return (url: null, error: 'path');
  }
  var userInfo = '';
  if (uri.userInfo.isNotEmpty) {
    final parts = uri.userInfo.split(':');
    final user = Uri.decodeComponent(parts.first);
    if (user.isEmpty) return (url: null, error: 'format');
    final pass =
        parts.length > 1 ? Uri.decodeComponent(parts.sublist(1).join(':')) : '';
    userInfo = pass.isEmpty
        ? '${Uri.encodeComponent(user)}@'
        : '${Uri.encodeComponent(user)}:${Uri.encodeComponent(pass)}@';
  }
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  return (url: '${uri.scheme}://$userInfo$host:${uri.port}', error: null);
}

/// 手动代理（设置页填写）：系统代理检测不到时（浏览器单独
/// 代理、TUN 未覆盖本 App 等，诊断 proxy=none 且海外握手
/// 被掐）由用户明确指定。设置后覆盖一切自动检测，解析器/
/// mpv/探针共用；国内与 LAN 仍直连（出口决策不变）。
/// 凭据只存本机文件，UI 与诊断一律脱敏显示。
class ManualProxy {
  ManualProxy._();

  static String _url = '';
  static bool _loaded = false;

  static bool get configured => _url.isNotEmpty;
  static String get url => _url;

  /// 脱敏显示：host:port，带凭据时 `•••@host:port`。
  static String get maskedDisplay {
    if (_url.isEmpty) return '';
    final uri = Uri.tryParse(_url);
    if (uri == null) return '';
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    final auth = uri.userInfo.isNotEmpty ? '•••@' : '';
    return '$auth$host:${uri.port}';
  }

  /// 出口决策用的代理信息：source=manual，诊断显示
  /// proxy=manual:<host>（不含凭据）。NO_PROXY 名单照常生效。
  static ProxyInfo? get info => configured
      ? ProxyInfo(_url, 'manual',
          bypassPatterns: parseNoProxyPatterns(
              Platform.environment['NO_PROXY'] ??
                  Platform.environment['no_proxy']))
      : null;

  static Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}.sb_manual_proxy');
  }

  /// 启动时加载（installEgressProxyOverride 内调用，幂等）。
  /// 文件内容无效时忽略（如实回自动检测，不假装生效）。
  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final f = await _file();
      if (!await f.exists()) return;
      final parsed = parseManualProxy(await f.readAsString());
      if (parsed.url != null) _url = parsed.url!;
    } catch (_) {}
  }

  /// 保存用户填写：校验通过才落盘并立即生效（刷新出口）。
  /// 返回错误码（同 parseManualProxy），null=成功。
  static Future<String?> save(String raw) async {
    final parsed = parseManualProxy(raw);
    if (parsed.url == null) return parsed.error ?? 'format';
    _url = parsed.url!;
    _loaded = true;
    try {
      final f = await _file();
      await f.writeAsString(_url);
      if (!Platform.isWindows) {
        // 含凭据时收紧权限（尽力而为，失败不阻断保存）
        await Process.run('chmod', ['600', f.path])
            .timeout(const Duration(seconds: 2));
      }
    } catch (_) {}
    _applyToEgress();
    return null;
  }

  /// 清除手动代理，回自动检测。
  static Future<void> clear() async {
    _url = '';
    _loaded = true;
    try {
      final f = await _file();
      if (await f.exists()) await f.delete();
    } catch (_) {}
    _applyToEgress();
  }

  static void _applyToEgress() {
    resetSystemProxyCache();
    _egressProxyInfo = info;
  }

  /// 仅测试：直接设定内存值（不落盘）。
  static void setForTest(String url) {
    _url = url;
    _loaded = true;
    _applyToEgress();
  }
}

ProxyInfo? _egressProxyInfo;
bool _egressInstalled = false;

/// 当前解析出口代理（诊断用，null=直连/未检测）。
ProxyInfo? get egressProxyInfo => _egressProxyInfo;

/// 某 URL 的解析出口描述（纯诊断）：与 mpv 同格式。
String describeEgressFor(String url) {
  final used = playbackProxyUrl(
          url: url, variant: PlaybackVariant.normal, proxy: _egressProxyInfo) !=
      null;
  return describePlaybackProxy(_egressProxyInfo, used: used);
}

class _EgressHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (uri) {
      final proxyUrl = playbackProxyUrl(
          url: uri.toString(),
          variant: PlaybackVariant.normal,
          proxy: _egressProxyInfo);
      return dartProxyDirective(proxyUrl);
    };
    final info = _egressProxyInfo;
    if (info != null) {
      final uri = Uri.tryParse(info.url);
      if (uri != null && uri.userInfo.isNotEmpty) {
        final parts = uri.userInfo.split(':');
        client.addProxyCredentials(
          uri.host,
          uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80),
          '',
          HttpClientBasicCredentials(
            Uri.decodeComponent(parts.first),
            parts.length > 1
                ? Uri.decodeComponent(parts.sublist(1).join(':'))
                : '',
          ),
        );
      }
    }
    return client;
  }
}

/// 安装解析出口（启动时调用）：检测系统代理并装全局
/// HttpOverrides。检测失败=直连，绝不拖垮启动。重复调用
/// 只刷新检测结果（用户中途开关代理后重解析即生效，
/// 配合缓存 TTL）。
Future<ProxyInfo?> installEgressProxyOverride() async {
  await ManualProxy.load();
  _egressProxyInfo = await detectSystemProxyCached();
  if (!_egressInstalled) {
    HttpOverrides.global = _EgressHttpOverrides();
    _egressInstalled = true;
  }
  return _egressProxyInfo;
}

/// 检测系统代理：环境变量优先；Windows 再读注册表
/// Internet Settings（ProxyEnable=1 时的 ProxyServer）。
/// 任何失败返回 null，绝不拖垮播放。
Future<ProxyInfo?> detectSystemProxy() async {
  try {
    final envBypass = parseNoProxyPatterns(
        Platform.environment['NO_PROXY'] ?? Platform.environment['no_proxy']);
    final fromEnv = parseProxyFromEnv(Platform.environment);
    if (fromEnv != null) {
      return ProxyInfo(fromEnv, 'env', bypassPatterns: envBypass);
    }
    if (!Platform.isWindows) return null;
    const key =
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings';
    // ProxyOverride = Windows 版 NO_PROXY（分号分隔，可含
    // <local>）；与环境变量名单合并，任一命中即直连。
    var bypass = envBypass;
    try {
      final over =
          await Process.run('reg', ['query', key, '/v', 'ProxyOverride']);
      for (final line in '${over.stdout}'.split('\n')) {
        final m =
            RegExp(r'ProxyOverride\s+REG_SZ\s+(.+)$').firstMatch(line);
        if (m != null) {
          bypass = [
            ...bypass,
            ...parseNoProxyPatterns(m.group(1)!).where(
                (p) => !bypass.contains(p)),
          ];
        }
      }
    } catch (_) {}
    ProxyInfo? withBypass(ProxyInfo? info) => info == null
        ? null
        : ProxyInfo(info.url, info.source, bypassPatterns: bypass);
    final enable =
        await Process.run('reg', ['query', key, '/v', 'ProxyEnable']);
    if (!parseWindowsProxyEnable('${enable.stdout}')) {
      // ProxyEnable 关时仍可能有 PAC 自动配置（AutoConfigURL）
      return withBypass(await _detectPacProxy(key));
    }
    final server =
        await Process.run('reg', ['query', key, '/v', 'ProxyServer']);
    for (final line in '${server.stdout}'.split('\n')) {
      final m = RegExp(r'ProxyServer\s+REG_SZ\s+(.+)$').firstMatch(line);
      if (m != null) {
        final parsed = parseWindowsProxyServer(m.group(1)!);
        if (parsed != null) {
          return ProxyInfo(parsed, 'registry', bypassPatterns: bypass);
        }
      }
    }
    return withBypass(await _detectPacProxy(key));
  } catch (_) {}
  return null;
}

/// PAC 自动配置兜底：读 AutoConfigURL，取脚本首个静态
/// PROXY 指令。file:// 本地读，http(s) 直连拉（PAC 多在
/// 本地/局域网；拉不到如实返回 null）。
Future<ProxyInfo?> _detectPacProxy(String key) async {
  try {
    final r = await Process.run('reg', ['query', key, '/v', 'AutoConfigURL']);
    String? pacUrl;
    for (final line in '${r.stdout}'.split('\n')) {
      final m = RegExp(r'AutoConfigURL\s+REG_SZ\s+(.+)$').firstMatch(line);
      if (m != null) pacUrl = m.group(1)!.trim();
    }
    if (pacUrl == null || pacUrl.isEmpty) return null;
    String text;
    if (pacUrl.startsWith('file://')) {
      text = await File(Uri.parse(pacUrl).toFilePath())
          .readAsString()
          .timeout(const Duration(seconds: 3));
    } else {
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      try {
        final req = await client
            .getUrl(Uri.parse(pacUrl))
            .timeout(const Duration(seconds: 3));
        final res = await req.close().timeout(const Duration(seconds: 3));
        text = await res.transform(utf8.decoder).join();
      } finally {
        client.close(force: true);
      }
    }
    final parsed = parsePacProxy(text);
    if (parsed != null) return ProxyInfo(parsed, 'pac');
  } catch (_) {}
  return null;
}

Future<ProxyInfo?>? _proxyCache;
DateTime? _proxyCacheAt;

/// 系统代理检测（全进程只检一次）：探针与播放器共用同一
/// 结果，避免两边检测时机不同得出不同出口。
/// 60 秒 TTL：用户中途开关系统代理后，下一轮解析/播放
/// 能跟上，不必重启 App（旧版全进程只检一次，诊断里
/// proxy=none 可能只是启动时代理还没开）。
Future<ProxyInfo?> detectSystemProxyCached() {
  // 手动代理覆盖自动检测：用户明确指定即最高优先级，
  // 解析器/mpv/探针经此共用同一出口。
  final manual = ManualProxy.info;
  if (manual != null) {
    _egressProxyInfo = manual;
    return Future.value(manual);
  }
  final at = _proxyCacheAt;
  if (_proxyCache == null ||
      at == null ||
      DateTime.now().difference(at) > const Duration(seconds: 60)) {
    _proxyCacheAt = DateTime.now();
    _proxyCache = detectSystemProxy().then((info) {
      _egressProxyInfo = info;
      return info;
    });
  }
  return _proxyCache!;
}

/// 清除代理检测缓存（仅测试/系统代理变更后手动刷新用）。
void resetSystemProxyCache() {
  _proxyCache = null;
  _proxyCacheAt = null;
}

/// 可达性 GET（封顶版）：只读首块字节即断开，绝不整包
/// 下载。派生地址若忽略 Range 返回 200 整文件，旧
/// http.get 会把整个视频下完才返回（P1 审计）。
/// 返回 HTTP 状态码；失败返回 0。[client] 仅供测试注入。
Future<int> cappedRangeGetStatus(
  String url, {
  Map<String, String> headers = const {},
  Duration timeout = const Duration(seconds: 6),
  http.Client? client,
}) async {
  final own = client == null;
  final c = client ?? http.Client();
  try {
    final req = http.Request('GET', Uri.parse(url))
      ..headers.addAll({...headers, 'Range': 'bytes=0-0'});
    final res = await c.send(req).timeout(timeout);
    // 读到首块（或流结束）即取消订阅断开，不等整包。
    try {
      await res.stream.first.timeout(timeout);
    } catch (_) {
      // 空响应体/超时：状态码已拿到即可判定
    }
    return res.statusCode;
  } catch (_) {
    return 0;
  } finally {
    if (own) c.close();
  }
}


/// HLS 变体（master 清单一行 EXT-X-STREAM-INF + 下一行地址）。
class HlsVariantInfo {
  const HlsVariantInfo(this.url, {this.bandwidth = 0, this.resolution = ''});
  final String url;
  final int bandwidth;
  final String resolution;
}

/// 解析 master 清单变体（纯函数，相对地址按 [base] 补全）。
List<HlsVariantInfo> parseHlsVariants(String text, String base) {
  final out = <HlsVariantInfo>[];
  int? bw;
  var res = '';
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.startsWith('#EXT-X-STREAM-INF:')) {
      bw = int.tryParse(
          RegExp(r'BANDWIDTH=(\d+)').firstMatch(line)?.group(1) ?? '');
      res = RegExp(r'RESOLUTION=([\dx]+)').firstMatch(line)?.group(1) ?? '';
    } else if (line.isNotEmpty && !line.startsWith('#') && bw != null) {
      out.add(HlsVariantInfo(Uri.parse(base).resolve(line).toString(),
          bandwidth: bw, resolution: res));
      bw = null;
      res = '';
    }
  }
  return out;
}

/// media 清单首个分片地址（纯函数；含 EXT-X-MAP init 优先）。
String? firstHlsSegmentUrl(String text, String base) {
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.startsWith('#EXT-X-MAP:')) {
      final uri = RegExp(r'URI="([^"]+)"').firstMatch(line)?.group(1);
      if (uri != null) return Uri.parse(base).resolve(uri).toString();
    }
    if (line.isNotEmpty && !line.startsWith('#')) {
      return Uri.parse(base).resolve(line).toString();
    }
  }
  return null;
}

/// 分段级探针（2026-12-16 YouTube 直播真机：清单探针
/// 200、mpv 分段 https EOF at 0，旧诊断分不清是分段被拒
/// 还是 mpv 形态问题）。同头同出口拉 master→最高码率
/// 变体（mpv 默认选档）→首分片 Range 首 1KB，只记
/// 状态/字节/主机，不记完整地址。失败返回说明串，
/// 绝不拖垮播放。
Future<String> probeHlsSegments(String url,
    {Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 4),
    PlaybackVariant variant = PlaybackVariant.normal,
    Future<ProxyInfo?> Function()? proxyDetector,
    http.Client Function(String? proxyUrl)? clientFactory}) async {
  final proxyInfo = await (proxyDetector ?? detectSystemProxyCached)();
  final proxyUrl =
      playbackProxyUrl(url: url, variant: variant, proxy: proxyInfo);
  final client = (clientFactory ?? probeHttpClient)(proxyUrl);
  Future<(int, List<int>, String)> fetch(String u, {bool range = false}) =>
      _probeFetch(client, headers, timeout, u, range: range);

  try {
    final (masterStatus, masterBody, masterFinal) = await fetch(url);
    final masterText = utf8.decode(masterBody, allowMalformed: true);
    if (masterStatus != 200 || !masterText.contains('#EXTM3U')) {
      return 'master HTTP $masterStatus bytes=${masterBody.length}';
    }
    final variants = parseHlsVariants(masterText, masterFinal);
    var mediaText = masterText;
    var mediaFinal = masterFinal;
    var variantDesc = 'media-direct';
    if (variants.isNotEmpty) {
      variants.sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
      final top = variants.first;
      variantDesc =
          'variants=${variants.length} top=${top.resolution}@${top.bandwidth} '
          'host=${Uri.parse(top.url).host}';
      final (vs, vb, vf) = await fetch(top.url);
      if (vs != 200) return '$variantDesc variantPlaylist HTTP $vs';
      mediaText = utf8.decode(vb, allowMalformed: true);
      mediaFinal = vf;
    }
    final segment = firstHlsSegmentUrl(mediaText, mediaFinal);
    if (segment == null) return '$variantDesc no-segment';
    final (ss, sb, sf) = await fetch(segment, range: true);
    return '$variantDesc segment HTTP $ss bytes=${sb.length} '
        'host=${Uri.parse(sf).host}';
  } catch (e) {
    return 'segment-probe-error ${e.runtimeType}';
  } finally {
    client.close();
  }
}

/// 探针同头同出口 GET（跟随重定向、响应封顶 256KB，
/// Range 时只读首 1KB）。返回 (状态, 字节, 最终地址)。
Future<(int, List<int>, String)> _probeFetch(http.Client client,
    Map<String, String>? headers, Duration timeout, String u,
    {bool range = false}) async {
  var current = Uri.parse(u);
  for (var hop = 0; hop <= 5; hop++) {
    final req = http.Request('GET', current)
      ..followRedirects = false
      ..headers.addAll({...?headers, if (range) 'Range': 'bytes=0-1023'});
    final res = await client.send(req).timeout(timeout);
    final loc = res.headers['location'];
    if (res.statusCode >= 300 &&
        res.statusCode < 400 &&
        loc != null &&
        loc.isNotEmpty &&
        hop < 5) {
      await res.stream.drain<void>().timeout(timeout, onTimeout: () {});
      current = current.resolve(loc);
      continue;
    }
    final body = <int>[];
    await for (final chunk in res.stream.timeout(timeout)) {
      body.addAll(chunk.take(262144 - body.length));
      if (body.length >= (range ? 1024 : 262144)) break;
    }
    return (res.statusCode, body, current.toString());
  }
  return (0, const <int>[], current.toString());
}

/// 直播 master 选档结果：给 mpv 的变体清单 + 独立音频
/// rendition（若有）+ 诊断串。selection 为空 = 没选出
/// （非 master/抓取失败/音频组缺失），调用方照 master 播。
class LiveHlsVariantResolution {
  const LiveHlsVariantResolution(this.selection, this.diagnostic);
  final HlsSourceSelection? selection;
  final String diagnostic;
}

/// 直播 HLS 选档（2026-12-16 YouTube 直播真机：master
/// 交 mpv 自选 1080p 最高档，分段 https EOF at 0 不出画；
/// 同头同出口分段探针 HTTP 200 bytes=8191，出口与分段
/// 本身都通，是 mpv 处理 master 形态的问题）。改为 App
/// 先选 ≤720p 变体清单直给 mpv，变体引用的 EXT-X-MEDIA
/// 独立音频 rendition 作外挂音轨同播（只给变体必然无声）；
/// 音画合一变体单路播。顺带探选中变体首分片留诊断。
/// 任何失败 selection=null，调用方回退 master，不拖垮播放。
Future<LiveHlsVariantResolution> resolveLiveHlsVariant(String url,
    {Map<String, String>? headers,
    int maxHeight = 720,
    Duration timeout = const Duration(seconds: 4),
    PlaybackVariant variant = PlaybackVariant.normal,
    Future<ProxyInfo?> Function()? proxyDetector,
    http.Client Function(String? proxyUrl)? clientFactory}) async {
  final proxyInfo = await (proxyDetector ?? detectSystemProxyCached)();
  final proxyUrl =
      playbackProxyUrl(url: url, variant: variant, proxy: proxyInfo);
  final client = (clientFactory ?? probeHttpClient)(proxyUrl);
  try {
    final (masterStatus, masterBody, masterFinal) =
        await _probeFetch(client, headers, timeout, url);
    final masterText = utf8.decode(masterBody, allowMalformed: true);
    if (masterStatus != 200 || !masterText.contains('#EXTM3U')) {
      return LiveHlsVariantResolution(
          null, 'master HTTP $masterStatus bytes=${masterBody.length}');
    }
    final variants = parseHlsVariants(masterText, masterFinal);
    if (variants.isEmpty) {
      return const LiveHlsVariantResolution(null, 'media-direct');
    }
    final selection =
        selectHlsSource(masterText, masterFinal, maxHeight: maxHeight);
    if (selection == null) {
      return LiveHlsVariantResolution(
          null, 'variants=${variants.length} no-selection');
    }
    final audioDesc = selection.hasSeparateAudio
        ? 'separate'
        : selection.declaredAudioGroupMissing
            ? 'missing-group=${selection.audioGroup}'
            : 'muxed';
    var desc = 'variants=${variants.length} '
        'selected=${selection.width}x${selection.height}'
        '@${selection.bandwidth} audio=$audioDesc '
        'host=${Uri.parse(selection.videoUrl).host}';
    if (selection.declaredAudioGroupMissing) {
      // 只播变体必然无声：不选档，交回 master 让 mpv 自选。
      return LiveHlsVariantResolution(null, desc);
    }
    // 选中变体首分片探针（诊断：分段被拒 vs mpv 形态）。
    try {
      final (vs, vb, vf) =
          await _probeFetch(client, headers, timeout, selection.videoUrl);
      if (vs != 200) {
        desc = '$desc variantPlaylist HTTP $vs';
      } else {
        final segment = firstHlsSegmentUrl(
            utf8.decode(vb, allowMalformed: true), vf);
        if (segment == null) {
          desc = '$desc no-segment';
        } else {
          final (ss, sb, sf) = await _probeFetch(
              client, headers, timeout, segment,
              range: true);
          desc = '$desc segment HTTP $ss bytes=${sb.length} '
              'host=${Uri.parse(sf).host}';
        }
      }
    } catch (e) {
      desc = '$desc segment-probe-error ${e.runtimeType}';
    }
    return LiveHlsVariantResolution(selection, desc);
  } catch (e) {
    return LiveHlsVariantResolution(
        null, 'live-variant-error ${e.runtimeType}');
  } finally {
    client.close();
  }
}

/// 探针结论是否支持 range-proxy 中转兜底（纯函数）：
/// 单文件形态（MP4/TS/FLV）且上游认有界 Range（206，
/// 总长可知、seek 可用）才中转。HLS 清单中转需清单
/// 改写+分片子注册，未做，不假装支持；直播不适用。
bool probeSupportsRangeProxyFallback(PlaybackProbeResult? probe) =>
    probe != null &&
    probe.statusCode == 206 &&
    (probe.kind == ProbeContentKind.mp4 ||
        probe.kind == ProbeContentKind.ts ||
        probe.kind == ProbeContentKind.flv);
