import 'dart:convert';

import 'package:http/http.dart' as http;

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
  });
  final ProbeContentKind kind;
  final int statusCode;
  final String finalHost;
  final String contentType;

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
      };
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
Future<PlaybackProbeResult> probePlaybackUrl(String url,
    {Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 4)}) async {
  if (!shouldProbePlaybackUrl(url)) {
    return const PlaybackProbeResult(
        kind: ProbeContentKind.unknown, statusCode: 0, finalHost: '');
  }
  final client = http.Client();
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
      );
    }
    return PlaybackProbeResult(
        kind: ProbeContentKind.unknown, statusCode: 0, finalHost: current.host);
  } catch (_) {
    return PlaybackProbeResult(
        kind: ProbeContentKind.unreachable,
        statusCode: 0,
        finalHost: Uri.tryParse(url)?.host ?? '');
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
  if (e.contains('certificate') ||
      ((e.contains('tls') || e.contains('ssl')) &&
          (e.contains('verif') || e.contains('handshake')))) {
    return MpvFailureKind.tlsCert;
  }
  if (e.contains('http error 403') ||
      e.contains('403 forbidden') ||
      e.contains('error 403')) {
    return MpvFailureKind.http403;
  }
  if (e.contains('avformat_open_input')) return MpvFailureKind.avformatOpen;
  if (e.contains('failed to recognize file format') ||
      e.contains('error reading header')) {
    return MpvFailureKind.formatUnrecognized;
  }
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

  /// 重新解析/转交后端。
  reResolve,
}

/// 阶梯决策（纯函数）：按失败类别给下一动作，已试过或
/// 超过 [maxAttempts] 返回 null（诚实放弃并报诊断）。
RepairAction? nextRepairAction(
  MpvFailureKind kind, {
  required Set<RepairAction> tried,
  required int attempts,
  int maxAttempts = 3,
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
        RepairAction.reResolve,
      ],
    MpvFailureKind.formatUnrecognized => const [
        RepairAction.forceHlsDemuxer,
        RepairAction.clearDemuxer,
        RepairAction.reResolve,
      ],
    MpvFailureKind.eglSurface => const [
        RepairAction.hwdecOff,
        RepairAction.reResolve,
      ],
    MpvFailureKind.other => const [RepairAction.reResolve],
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
  });
  final bool? forceHlsDemuxer;
  final bool? cacheOnDisk;
  final bool? loadUnsafePlaylists;

  /// true 时本次播放关硬件解码（EGL 失败修复阶梯）。
  final bool? hwdecOff;

  PlaybackOptionOverrides merge(PlaybackOptionOverrides other) =>
      PlaybackOptionOverrides(
        forceHlsDemuxer: other.forceHlsDemuxer ?? forceHlsDemuxer,
        cacheOnDisk: other.cacheOnDisk ?? cacheOnDisk,
        loadUnsafePlaylists: other.loadUnsafePlaylists ?? loadUnsafePlaylists,
        hwdecOff: other.hwdecOff ?? hwdecOff,
      );
}
