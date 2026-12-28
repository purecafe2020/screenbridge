import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'pull_pacer.dart';

/// 有界 Range 本地代理：googlevideo（尤其 ANDROID 客户端签发）
/// 地址只认有界 Range，mpv/ffmpeg 的开放式 bytes=0- 请求被
/// 403/空响应（真机 2026-12-15：有界探针 206、开放探针空、
/// 播放器 403）。本代理在 loopback 上把 mpv 的请求翻译成
/// 一连串有界 Range 上游请求并流式转发，mpv 看到的是普通
/// 本地 HTTP 流。只绑 127.0.0.1、随机端口、token 路径，
/// 不对外提供服务。
///
/// 稳定性要点（2026-12-15 审计）：
/// - 出口与 mpv 原本应走的出口一致：调用方把系统代理决策
///   结果传入，代理上游经同一代理发请求——否则需代理的
///   网络下 mpv 能通、代理直连 googlevideo 却被拒/限速，
///   双轨经代理反而比直连更差。
/// - 后缀 Range（bytes=-N，mp4 moov 定位常用）正确翻译，
///   不再当无 Range 返回整文件。
/// - 上游忽略 Range 返回 200 整文件时按请求区间跳读/截断，
///   不把整文件塞给只要一小段的 mpv。
/// - 单块上游瞬态失败（5xx/429/连接重置/403/416）同块重试
///   一次并换 `&range=` 参数形态（googlevideo 认的另一种
///   有界请求形状，合并下载已验证）。416 在 cursor 未到
///   总长时可能是形态被拒而非真 EOF，换形态重试后仍 416
///   才按 EOF 收尾。
/// - 206 错位（Content-Range 起点 != cursor）或无
///   Content-Range 且 Content-Length 超过请求区间长
///   （无法证明起始偏移）整块丢弃同位置重拉并换形态，
///   封顶收尾，不把错位字节拼进音轨。
/// - 首块小（快速出画/seek 响应）、后续大块（吞吐）；
///   逐片 flush 背压转发，不在内存里堆整块。
/// - 客户端断开与上游断流严格区分：首块头写出后
///   detachSocket 原始套接字监听 FIN/RST（dart:io 的
///   HttpResponse.done/flush 对客户端断开无可靠信号，
///   实测 flush 挂死、done 不触发），客户端已走立即
///   取消上游并收尾，不再逐块拉上游。
/// - 上游连接/空闲超时：上游挂死时及时收尾让 mpv 走
///   备选链，而不是无限缓冲。
/// - 每条注册流计数诊断（diagnosticsSnapshot）：上游
///   请求/状态码分布/重试/续拉/空块/错位/cursor/已发
///   字节/限速等待/最后错误，只记 host 与状态码/异常
///   类型，不含 URL/签名/头。
/// - 播放节奏限速（2026-12-21，pull_pacer.dart）：
///   googlevideo 全速拉约 12.5MiB 后 403（VM 实测），
///   按约 1x+缓冲拉稳定。每条 serve 连接一个令牌桶：
///   突发额度保起播/seek，之后上游拉取封顶约 2x 估算
///   码率（URL dur/clen/bitrate 提示或角色默认），
///   领先太多就暂停拉下一块。只限 googlevideo，通用
///   中转（overrides 强开）不限——别家 CDN 没这毛病，
///   无时长信息时限速反而可能饿死高码率源。

const int kRangeProxyChunkBytes = 4 * 1024 * 1024;
const int kRangeProxyFirstChunkBytes = 512 * 1024;

/// 是否需要走有界 Range 代理的主机（纯函数）。
bool needsBoundedRangeProxy(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  // HLS 清单/分片永不走有界 Range 代理：清单是持续更新的
  // 小文本，代理按文件 cursor 续拉会截断/空块，mpv 拿到
  // 999 字节后 EOF 重连、一直缓冲不出画（2026-12-16
  // YouTube 直播 manifest.googlevideo.com 真机）。清单与
  // 分片请求天然有界，mpv 直连即可。
  if (host == 'manifest.googlevideo.com' ||
      host.endsWith('.manifest.googlevideo.com')) {
    return false;
  }
  final path = uri.path.toLowerCase();
  if (path.endsWith('.m3u8') ||
      path.contains('/api/manifest/') ||
      path.contains('/manifest/hls')) {
    return false;
  }
  return host == 'googlevideo.com' || host.endsWith('.googlevideo.com');
}

/// Range 请求形态（纯解析结果）。
sealed class RangeRequest {
  const RangeRequest();
}

/// bytes=start-end / bytes=start-（end 为 null 表示到文件尾）。
class SpanRange extends RangeRequest {
  const SpanRange(this.start, this.end);
  final int start;
  final int? end;
}

/// bytes=-N：文件最后 N 字节。
class SuffixRange extends RangeRequest {
  const SuffixRange(this.length);
  final int length;
}

/// 解析 Range 头（纯函数）：无/非法/多段返回 null（按整文件处理）。
RangeRequest? parseRangeRequest(String? header) {
  if (header == null) return null;
  final m = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
  if (m == null) return null;
  final startRaw = m.group(1)!;
  final endRaw = m.group(2)!;
  if (startRaw.isEmpty && endRaw.isEmpty) return null;
  if (startRaw.isEmpty) {
    final len = int.parse(endRaw);
    return len > 0 ? SuffixRange(len) : null;
  }
  final start = int.parse(startRaw);
  final end = endRaw.isEmpty ? null : int.parse(endRaw);
  if (end != null && end < start) return null;
  return SpanRange(start, end);
}

/// 兼容旧调用：只认 span 形态，后缀/非法返回 null。
(int, int?)? parseRangeHeader(String? header) {
  final r = parseRangeRequest(header);
  return r is SpanRange ? (r.start, r.end) : null;
}

/// 把 [start, end] 切成 ≤chunk 的有界区间（纯函数）。
/// end 为 null 时只给第一块（总长未知，靠上游 Content-Range 续）。
List<(int, int)> boundedChunkPlan(int start, int? end,
    {int chunk = kRangeProxyChunkBytes}) {
  if (end != null && end < start) return const [];
  final firstEnd = end == null
      ? start + chunk - 1
      : (start + chunk - 1 < end ? start + chunk - 1 : end);
  if (end == null) return [(start, firstEnd)];
  final out = <(int, int)>[];
  var s = start;
  while (s <= end) {
    final e = s + chunk - 1 < end ? s + chunk - 1 : end;
    out.add((s, e));
    s = e + 1;
  }
  return out;
}

/// 上游请求头清洗（纯函数）：逐跳头与 Range/Host 不能原样
/// 转发（Host 不符会被 CDN 拒，Range 由代理逐块设置）。
Map<String, String> sanitizedProxyHeaders(Map<String, String> headers) {
  const drop = {
    'host',
    'range',
    'content-length',
    'connection',
    'proxy-connection',
    'keep-alive',
    'transfer-encoding',
    // 上游 client autoUncompress=false：转发 gzip 字节而
    // 下游无 Content-Encoding 会把垃圾喂给 mpv。
    'accept-encoding',
    'te',
    'trailer',
    'upgrade',
  };
  return {
    for (final e in headers.entries)
      if (!drop.contains(e.key.toLowerCase())) e.key: e.value,
  };
}

/// googlevideo `&range=` 参数形态地址（纯函数）：Range 头
/// 被拒时的第二种有界请求形状。
String rangeParamUrl(String url, int start, int end) {
  final uri = Uri.parse(url);
  final params = Map<String, String>.of(uri.queryParameters);
  params['range'] = '$start-$end';
  return uri.replace(queryParameters: params).toString();
}

/// 上游 findProxy 指令（纯函数）：无代理/畸形代理 =
/// DIRECT（显式直连，压过全局 HttpOverrides），否则
/// PROXY host:port。
String rangeProxyDirective(String? proxyUrl) {
  if (proxyUrl == null || proxyUrl.trim().isEmpty) return 'DIRECT';
  final uri = Uri.tryParse(proxyUrl.trim());
  if (uri == null || uri.host.isEmpty) return 'DIRECT';
  if (uri.scheme != 'http' && uri.scheme != 'https') return 'DIRECT';
  final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
  return 'PROXY ${uri.host}:$port';
}

/// 上游响应体开头要跳过的字节数（纯函数）。
///
/// 206 响应体就是请求区间，跳 0。200 有两种截然不同的
/// 形态，必须按 Content-Length 区分，误判会把音轨截断
/// 成解码错误（真机 2026-12-15：IOS 配对播 80 秒后
/// Error decoding audio）：
/// - 忽略 Range 返回整文件：Content-Length == 总长，
///   要跳过 cursor 字节；
/// - `&range=` 参数形态被接受：200 但响应体只是请求
///   区间（Content-Length == 区间长或 ≤ 剩余长），
///   跳 0。旧代码一律按整文件跳读，参数形态重试的块
///   被整块跳掉、响应提前结束，mpv 拿到截断的音轨。
int upstreamSkipBytes({
  required int statusCode,
  required int contentLength,
  required int? total,
  required int cursor,
  required int chunkEnd,
}) {
  if (statusCode != 200 || cursor <= 0) return 0;
  if (contentLength <= 0) return cursor; // 长度未知，按整文件保守跳读
  if (total != null) {
    if (contentLength >= total) return cursor; // 整文件
    return 0; // 部分响应（参数形态/剩余区间）
  }
  // 总长未知：响应体不超过请求区间长 = 部分响应；
  // 明显长于区间 = 整文件（或从 cursor 起的剩余，
  // 两者跳读都会错——但整文件是忽略 Range 的标准
  // 行为，剩余形态只出现在认 Range 的服务器上，
  // 那种服务器会回 206 不会回 200）。
  return contentLength <= chunkEnd - cursor + 1 ? 0 : cursor;
}

/// Content-Range 头的起始偏移（纯函数）：`bytes s-e/total`
/// 返回 s，缺失/畸形/`bytes */total` 返回 null。
int? contentRangeStart(String? header) {
  if (header == null) return null;
  final m = RegExp(r'^bytes (\d+)-').firstMatch(header.trim());
  return m == null ? null : int.parse(m.group(1)!);
}

/// 单条注册流的计数诊断。只记计数与脱敏错误
/// （状态码/异常类型/client-disconnect），绝不记
/// URL/签名/请求头。
class _StreamStats {
  int requests = 0;
  final Map<int, int> statusCounts = {};
  int retries = 0;

  /// 续拉：sent>0 但未满 want、继续下一块的次数。
  int continuations = 0;

  /// 空块：sent==0 同位置重拉的次数。
  int emptyChunks = 0;

  /// 错位丢弃：206 起点错位或无 Content-Range 超长的次数。
  int misaligned = 0;
  int cursor = 0;
  int sentBytes = 0;

  /// 限速等待次数/累计毫秒（pull_pacer）：paced>0 说明
  /// 上游拉取曾领先播放被按住，是限速在工作而非卡顿。
  int pacedWaits = 0;
  int pacedWaitMs = 0;

  /// 最后未恢复的错误：none / status-<码> / 异常类型 /
  /// client-disconnect。成功发送一块或正常播完后清回
  /// none，终局错误保留，历史由各计数体现。
  String lastError = 'none';
}

class _Entry {
  _Entry(this.seq, this.url, this.headers, this.proxyUrl, this.role,
      this.durationSeconds);
  final int seq;

  /// 流角色：video / audio。双轨同走代理时诊断必须能
  /// 分清是哪条轨失败（audio-only 失败曾与画面轨混在一
  /// 起无法定位，2026-12-18 教训 5）。
  final String role;
  final String url;
  final Map<String, String> headers;

  /// 上游出口代理（与 mpv 原本的系统代理决策一致）；null 直连。
  final String? proxyUrl;

  /// 调用方已知的媒体时长（秒），限速估算码率用；
  /// null 时靠 URL dur/clen/bitrate 提示或角色默认。
  final double? durationSeconds;
  final _StreamStats stats = _StreamStats();

  /// 诊断只露 host，不露路径/签名参数。
  String get host {
    final h = Uri.tryParse(url)?.host ?? '';
    return h.isEmpty ? 'unknown' : h;
  }
}

/// 一次 _serve 的客户端连接状态。首块响应头写出后
/// detach 原始套接字：客户端 FIN/RST 在 socket 读侧
/// 立即可见，HttpResponse 则没有可靠断开信号。
class _ServeState {
  Socket? socket;

  /// 总长未知时手动 chunked 分帧；异常收尾不写终止块，
  /// 客户端能识别截断（旧 response.close() 会写终止块，
  /// 把截断伪装成完整文件）。
  bool chunked = false;
  bool clientGone = false;
  bool completedNormally = false;
  bool finished = false;
  StreamSubscription<List<int>>? bodySub;
  Completer<void>? bodyDone;
  final Completer<void> disconnected = Completer<void>();

  void onClientGone() {
    if (finished || clientGone) return;
    clientGone = true;
    if (!disconnected.isCompleted) disconnected.complete();
    final sub = bodySub;
    if (sub != null) unawaited(sub.cancel());
    final done = bodyDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// flush 与断开信号竞速：客户端已走时 flush 可能
  /// 挂死不抛，靠 disconnected 先完成解围。
  Future<bool> flushSocket() async {
    final s = socket;
    if (s == null) return false;
    try {
      await Future.any([s.flush(), disconnected.future]);
    } catch (_) {
      onClientGone();
      return false;
    }
    return !clientGone;
  }

  Future<void> finish() async {
    finished = true;
    final s = socket;
    if (s == null) return;
    socket = null;
    if (clientGone) {
      s.destroy();
      return;
    }
    try {
      if (chunked && completedNormally) s.add('0\r\n\r\n'.codeUnits);
      await s.close().timeout(const Duration(seconds: 2));
    } catch (_) {
      s.destroy();
    }
  }
}

class BoundedRangeProxy {
  BoundedRangeProxy({
    this.chunkBytes = kRangeProxyChunkBytes,
    this.firstChunkBytes = kRangeProxyFirstChunkBytes,
    this.maxEntries = 16,
    this.upstreamIdleTimeout = const Duration(seconds: 20),
    this.paceRateOverrideBytesPerSec,
    this.paceBurstOverrideBytes,
  });

  /// 限速覆盖（单测注入小值验证等待；生产恒 null 走
  /// pull_pacer 估算）。任一非 null 时对所有主机限速，
  /// 否则只限 googlevideo。
  final double? paceRateOverrideBytesPerSec;
  final int? paceBurstOverrideBytes;

  static final BoundedRangeProxy instance = BoundedRangeProxy();

  final int chunkBytes;
  final int firstChunkBytes;
  final int maxEntries;
  final Duration upstreamIdleTimeout;

  HttpServer? _server;
  final Map<String, _Entry> _entries = {};

  /// 最近注册的流（诊断用）：与 _entries 的服务 LRU
  /// 分开，在播流被新注册挤出服务表后诊断仍保留，
  /// 上限同 maxEntries，snapshot 行数有界。
  final List<_Entry> _recent = [];
  int _seq = 0;

  /// 注册上游地址，返回 loopback 播放地址。失败返回原地址。
  /// [proxyUrl] 为上游出口代理（系统代理决策结果），
  /// 与 mpv 直连时本应走的出口保持一致。
  Future<String> register(String url, Map<String, String> headers,
      {String? proxyUrl,
      String role = 'video',
      double? durationSeconds}) async {
    try {
      if (_server == null) {
        _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        _server!.listen(_handle, onError: (_) {});
      }
      final seq = ++_seq;
      final rand = Random.secure();
      final token =
          '$seq-${List.generate(4, (_) => rand.nextInt(1 << 32).toRadixString(16)).join()}';
      final entry = _Entry(seq, url, sanitizedProxyHeaders(headers), proxyUrl,
          role, durationSeconds);
      _entries[token] = entry;
      _recent.add(entry);
      while (_recent.length > maxEntries) {
        _recent.removeAt(0);
      }
      // LRU：只留最近若干条（双轨+备选重试不会把在播的挤掉，
      // _handle 命中时会刷新新近度）。
      while (_entries.length > maxEntries) {
        _entries.remove(_entries.keys.first);
      }
      return 'http://127.0.0.1:${_server!.port}/$token';
    } catch (_) {
      return url;
    }
  }

  /// 每条有过上游请求的注册流一行计数诊断，格式如
  /// `range-proxy#3 role=audio host=rr1---sn-x.googlevideo.com req=12
  /// status={206:10,403:1,416:1} retry=1 cont=2 empty=0
  /// misalign=1 cursor=4194304 sent=8388608 paced=3
  /// pacedMs=4200 lastErr=none`。
  /// 只含 host 与计数/状态码/异常类型，不含 URL 路径、
  /// 签名参数或请求头，可安全拼进复制诊断。
  List<String> diagnosticsSnapshot() {
    final lines = <String>[];
    for (final entry in _recent) {
      final s = entry.stats;
      if (s.requests == 0) continue;
      final codes = s.statusCounts.keys.toList()..sort();
      final status = codes.map((c) => '$c:${s.statusCounts[c]}').join(',');
      lines.add('range-proxy#${entry.seq} role=${entry.role} '
          'host=${entry.host} '
          'req=${s.requests} status={$status} retry=${s.retries} '
          'cont=${s.continuations} empty=${s.emptyChunks} '
          'misalign=${s.misaligned} cursor=${s.cursor} '
          'sent=${s.sentBytes} paced=${s.pacedWaits} '
          'pacedMs=${s.pacedWaitMs} lastErr=${s.lastError}');
    }
    return lines;
  }

  /// 丢弃上游响应：取消订阅断开连接，不 drain。
  /// drain 会把整块/整文件下载完才丢（后缀探针遇
  /// 忽略 Range 的 200 整文件时等于先下完整文件）。
  static void _discard(HttpClientResponse res) {
    try {
      unawaited(res.listen((_) {}, onError: (_) {}).cancel());
    } catch (_) {}
  }

  HttpClient _upstreamClient(_Entry entry) {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = upstreamIdleTimeout
      // Range 字节数学（skip/want/Content-Length）按原始
      // 字节算：Dart 默认自动 gzip 解压会让响应体字节数
      // 与 Content-Length 脱钩，错位截断。媒体流本已压缩，
      // 关掉自动解压零损失。
      ..autoUncompress = false;
    // 显式 findProxy：决策直连时必须写 DIRECT，否则全局
    // HttpOverrides 会按自己的决策再套一层系统代理，
    // 与 mpv 出口不一致（P1）。畸形代理地址同样 DIRECT。
    client.findProxy = (_) => rangeProxyDirective(entry.proxyUrl);
    final uri = entry.proxyUrl == null ? null : Uri.tryParse(entry.proxyUrl!);
    if (uri != null && uri.host.isNotEmpty && uri.userInfo.isNotEmpty) {
      try {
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
      } catch (_) {
        // 凭据畸形（坏 % 转义）：不带凭据发，代理拒了如实失败
      }
    }
    return client;
  }

  Future<void> _handle(HttpRequest req) async {
    final token =
        req.uri.pathSegments.isEmpty ? '' : req.uri.pathSegments.first;
    final entry = _entries.remove(token);
    if (entry == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    _entries[token] = entry; // LRU 刷新
    final range = parseRangeRequest(req.headers.value('range'));
    final client = _upstreamClient(entry);
    try {
      await _serve(req, entry, client, range);
    } catch (_) {
      // 客户端断开/上游失败：静默收尾，mpv 侧按断流处理
    } finally {
      client.close(force: true);
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  /// 发一块上游有界请求。403/416/5xx/429/连接失败时同块
  /// 重试一次并换形态（Range 头 <-> &range= 参数）。
  /// 416 加入重试：cursor 未到总长时可能是请求形态被拒，
  /// 换参数形态可成功；真 EOF 时第二次仍 416，调用方
  /// 按 EOF 收尾。[paramFirst] 为错位/超长丢弃后的重拉
  /// 先用参数形态。返回响应或 null（不可达兜底）。
  Future<HttpClientResponse?> _fetchChunk(
    HttpClient client,
    _Entry entry,
    int start,
    int chunkEnd, {
    bool paramFirst = false,
  }) async {
    final stats = entry.stats;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt == 1) stats.retries++;
      stats.requests++;
      stats.cursor = start;
      try {
        // &range= 参数形态是 googlevideo 专属形状：签名覆盖
        // 全部 query 的 CDN（IG/微博类）加参数必挂，通用
        // 中转时只对 googlevideo 换形态，其余同形态重试。
        final useParam = needsBoundedRangeProxy(entry.url) &&
            (paramFirst ? attempt == 0 : attempt == 1);
        final url =
            useParam ? rangeParamUrl(entry.url, start, chunkEnd) : entry.url;
        final up = await client.getUrl(Uri.parse(url));
        entry.headers.forEach(up.headers.set);
        if (!useParam) up.headers.set('Range', 'bytes=$start-$chunkEnd');
        final res = await up.close().timeout(const Duration(seconds: 15));
        stats.statusCounts[res.statusCode] =
            (stats.statusCounts[res.statusCode] ?? 0) + 1;
        if (res.statusCode == 200 || res.statusCode == 206) return res;
        final retryable = res.statusCode == 403 ||
            res.statusCode == 416 ||
            res.statusCode == 429 ||
            res.statusCode >= 500;
        _discard(res);
        if (!retryable || attempt == 1) {
          stats.lastError = 'status-${res.statusCode}';
          // 把状态码带回去由调用方呈现（首块时）
          throw _UpstreamStatus(res.statusCode);
        }
      } on _UpstreamStatus {
        rethrow;
      } catch (e) {
        if (attempt == 1) {
          // 只记异常类型，异常消息可能含签名 URL
          stats.lastError = e.runtimeType.toString();
          rethrow;
        }
        // 连接重置等瞬态：换形态再试一次
      }
    }
    return null;
  }

  Future<void> _serve(HttpRequest req, _Entry entry, HttpClient client,
      RangeRequest? range) async {
    final state = _ServeState();
    try {
      await _serveInner(req, entry, client, range, state);
    } finally {
      await state.finish();
    }
  }

  Future<void> _serveInner(HttpRequest req, _Entry entry, HttpClient client,
      RangeRequest? range, _ServeState state) async {
    final stats = entry.stats;
    // 播放节奏限速：每条 serve 连接一个令牌桶，seek 走
    // 新连接天然拿新突发额度（旧连接的欠账不拖累 seek
    // 起播）；mpv 偶尔并行探针连接各拿一份突发，可接受
    // ——探针区间小。只限 googlevideo（见类注释）。
    final hints = mediaHintsFromUrl(entry.url);
    final durationHint = entry.durationSeconds ?? hints.durationSeconds;
    final pacer = (needsBoundedRangeProxy(entry.url) ||
            paceRateOverrideBytesPerSec != null ||
            paceBurstOverrideBytes != null)
        ? PullPacer(
            rateBytesPerSec: paceRateOverrideBytesPerSec ??
                playbackPaceRateBytesPerSec(
                  role: entry.role,
                  totalBytes: hints.totalBytes,
                  durationSeconds: durationHint,
                  bitrateBps: hints.bitrateBps,
                ),
            burstBytes: paceBurstOverrideBytes ??
                playbackPaceBurstBytes(
                  role: entry.role,
                  totalBytes: hints.totalBytes,
                  durationSeconds: durationHint,
                  bitrateBps: hints.bitrateBps,
                ),
          )
        : null;
    var paceRateRefined = false;

    /// 拉取前预留额度：领先播放太多就在这里暂停上游
    /// 拉取（不发请求、不占连接），等令牌攒够。等待与
    /// 客户端断开竞速，客户端已走立即收尾不傻等。
    /// 返回 false 表示客户端已断开，调用方收尾。
    Future<bool> paceWait(int bytes) async {
      if (pacer == null) return true;
      final wait = pacer.reserve(bytes);
      if (wait <= Duration.zero) return true;
      stats.pacedWaits++;
      stats.pacedWaitMs += wait.inMilliseconds;
      await Future.any([Future<void>.delayed(wait), state.disconnected.future]);
      return !state.clientGone;
    }

    // 后缀 Range 要先知道总长：探一块 0-0 拿 Content-Range。
    int? start;
    int? endWanted;
    if (range is SpanRange) {
      start = range.start;
      endWanted = range.end;
    } else if (range is SuffixRange) {
      if (!await paceWait(1)) {
        stats.lastError = 'client-disconnect';
        return;
      }
      final HttpClientResponse? probe;
      try {
        probe = await _fetchChunk(client, entry, 0, 0);
      } on _UpstreamStatus catch (e) {
        // 旧代码探针异常直接抛到 _handle，响应以 200
        // 空体收尾，mpv 拿到假成功。如实回状态码。
        req.response.statusCode = e.statusCode;
        if (e.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
          req.response.headers.set('Content-Range', 'bytes */*');
        }
        return;
      } catch (_) {
        req.response.statusCode = HttpStatus.badGateway;
        return;
      }
      if (probe == null) return;
      // 忽略 Range 的 200 整文件没有 Content-Range，
      // Content-Length>探针区间长(1) 即总长；==1 时
      // 与参数形态部分响应不可区分，不猜。
      final total = _totalOf(probe) ??
          (probe.statusCode == 200 && probe.contentLength > 1
              ? probe.contentLength
              : null);
      _discard(probe);
      if (total == null || total == 0) {
        req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        return;
      }
      start = total > range.length ? total - range.length : 0;
      endWanted = total - 1;
    } else {
      start = 0;
    }
    var cursor = start;
    var first = true;
    var consecutiveFailures = 0;
    // 错位/超长丢弃后下一次重拉先换形态，两形态交替，
    // 同一形态重复请求只会重复同一坏响应。
    var paramFirstNext = false;
    while (true) {
      stats.cursor = cursor;
      // 限速时分块随速率收细（audio 不全速拉满 4MiB
      // 再长等）；video 常规速率下仍是整块，不变。
      // 首块不超过突发额度：audio 突发下限 256KiB 小于
      // 首块 512KiB 时若照拉，起播前先傻等数秒攒令牌。
      final size = first
          ? (pacer == null
              ? firstChunkBytes
              : min(firstChunkBytes, pacer.burstBytes))
          : (pacer == null
              ? chunkBytes
              : pacedChunkBytes(
                  rateBytesPerSec: pacer.rateBytesPerSec,
                  maxChunkBytes: chunkBytes,
                ));
      final chunkEnd = endWanted == null
          ? cursor + size - 1
          : (cursor + size - 1 < endWanted ? cursor + size - 1 : endWanted);
      final paramFirst = paramFirstNext;
      paramFirstNext = false;
      // 拉取前限速：突发额度内零等待，之后平均拉取
      // 封顶约 2x 码率，领先播放就暂停在这里。
      if (!await paceWait(chunkEnd - cursor + 1)) {
        stats.lastError = 'client-disconnect';
        return;
      }
      final HttpClientResponse? res;
      try {
        res = await _fetchChunk(client, entry, cursor, chunkEnd,
            paramFirst: paramFirst);
      } on _UpstreamStatus catch (e) {
        if (first) {
          req.response.statusCode = e.statusCode;
          if (e.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
            // 总长未知时至少表明区间不可满足
            req.response.headers.set('Content-Range', 'bytes */*');
          }
        } else if (e.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
          // 非首块 416（已换形态重试过）：真 EOF，正常收尾
          state.completedNormally = true;
          stats.lastError = 'none';
        }
        return;
      } catch (_) {
        // 连接失败等（lastError 已在 _fetchChunk 记异常
        // 类型）：首块回 502 而非 200 空体；已发头则
        // 异常收尾，声明长度/chunked 终止块缺失让
        // mpv 识别截断。
        if (first) req.response.statusCode = HttpStatus.badGateway;
        return;
      }
      if (res == null) return;
      if (state.clientGone) {
        // 拉上游期间客户端已走：不再转发、不再拉下一块
        _discard(res);
        stats.lastError = 'client-disconnect';
        return;
      }
      final span = chunkEnd - cursor + 1;
      // 206 必须从 cursor 起：上游若回了错位区间（忽略
      // Range 起点却报 206），照单全收会把错位字节拼进
      // 音轨，解码器中途报 Error decoding audio。无
      // Content-Range 且 Content-Length 超过请求区间长
      // 同样无法证明起始偏移（可能从 0 起整文件冒充
      // 206）。两种都整块丢弃、同位置换形态重拉，
      // 封顶后收尾。
      final crStart = res.statusCode == 206
          ? contentRangeStart(res.headers.value('content-range'))
          : null;
      final misaligned = res.statusCode == 206 &&
          ((crStart != null && crStart != cursor) ||
              (crStart == null && res.contentLength > span));
      if (misaligned) {
        _discard(res);
        // 丢弃重拉同位置：退还预留，重拉时重新预留，
        // 不因上游坏响应双倍扣额度把播放饿住。
        pacer?.refund(chunkEnd - cursor + 1);
        stats.misaligned++;
        paramFirstNext = !paramFirst;
        if (++consecutiveFailures > 3) return;
        continue;
      }
      final total = _totalOf(res);
      // 总长后知（Content-Range）+ 时长提示齐了就把
      // 限速从角色默认修正为 total/duration 的约 2x：
      // 4K 高码率不被默认速率饿死，低码率也不全速拉。
      if (pacer != null &&
          !paceRateRefined &&
          paceRateOverrideBytesPerSec == null &&
          total != null &&
          durationHint != null) {
        paceRateRefined = true;
        pacer.updateRate(playbackPaceRateBytesPerSec(
          role: entry.role,
          totalBytes: total,
          durationSeconds: durationHint,
          bitrateBps: hints.bitrateBps,
        ));
      }
      // 200 形态区分（整文件 vs 参数形态部分响应）见
      // upstreamSkipBytes：误判跳读会截断音轨。
      final skipBytes = upstreamSkipBytes(
        statusCode: res.statusCode,
        contentLength: res.contentLength,
        total: total,
        cursor: cursor,
        chunkEnd: chunkEnd,
      );
      final ignoredRange = skipBytes > 0;
      if (first) {
        // 部分响应（参数形态）的 Content-Length 是区间长
        // 不是总长，拿它当总长会算出 last<cursor 误报 416
        // 或声明错误长度截断响应。总长只认 Content-Range，
        // 或整文件 200 的 Content-Length。
        final effectiveTotal = total ??
            (res.statusCode == 200 && res.contentLength > span
                ? (skipBytes > 0
                    ? res.contentLength
                    : cursor + res.contentLength)
                : -1);
        int? declaredLength;
        if (effectiveTotal > 0) {
          final last = endWanted == null || endWanted >= effectiveTotal
              ? effectiveTotal - 1
              : endWanted;
          if (last < cursor) {
            req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            req.response.headers
                .set('Content-Range', 'bytes */$effectiveTotal');
            _discard(res);
            return;
          }
          declaredLength = last - cursor + 1;
          if (range != null) {
            req.response.headers
                .set('Content-Range', 'bytes $cursor-$last/$effectiveTotal');
          }
        }
        req.response.statusCode =
            range == null ? HttpStatus.ok : HttpStatus.partialContent;
        final ct = res.headers.contentType;
        if (ct != null) req.response.headers.contentType = ct;
        req.response.headers.set('Accept-Ranges', 'bytes');
        if (declaredLength != null) {
          req.response.headers.contentLength = declaredLength;
        } else {
          // 总长未知：手动 chunked 分帧（detach 后自理）
          req.response.headers.chunkedTransferEncoding = true;
        }
        first = false;
        if (req.method == 'HEAD') {
          _discard(res);
          return;
        }
        // 头写出后 detach 原始套接字监听客户端断开；
        // 此连接只服务这一次响应，seek 走新连接。
        req.response.headers.set('Connection', 'close');
        try {
          state.socket = await req.response.detachSocket(writeHeaders: true);
        } catch (e) {
          stats.lastError = e.runtimeType.toString();
          _discard(res);
          return;
        }
        state.chunked = declaredLength == null;
        state.socket!.listen((_) {},
            onError: (_) => state.onClientGone(), onDone: state.onClientGone);
        if (state.clientGone) {
          _discard(res);
          stats.lastError = 'client-disconnect';
          return;
        }
      }
      var sent = 0;
      var toSkip = skipBytes;
      // 整文件 200：一次转发完请求区间，不逐块重下跳读。
      // 部分 200（参数形态）：响应体就是本块，want=块长。
      final want = ignoredRange
          ? ((endWanted ??
                  (res.contentLength > 0 ? res.contentLength - 1 : chunkEnd)) -
              cursor +
              1)
          : span;
      final body = res.timeout(upstreamIdleTimeout).transform(
        StreamTransformer<List<int>, List<int>>.fromHandlers(
          handleData: (data, sink) {
            var chunk = data;
            if (toSkip > 0) {
              if (chunk.length <= toSkip) {
                toSkip -= chunk.length;
                return;
              }
              chunk = chunk.sublist(toSkip);
              toSkip = 0;
            }
            if (sent >= want) return;
            if (chunk.length > want - sent) {
              chunk = chunk.sublist(0, want - sent);
            }
            sent += chunk.length;
            sink.add(chunk);
          },
        ),
      );
      // 手动订阅转发而非 addStream/await for：上游错误、
      // 客户端断开、写满 want 三种结束严格区分。客户端
      // 断开（socket FIN/RST）立即取消上游订阅收尾；
      // 写满 want 立即取消，不再 drain 上游多余字节
      // （206 声明超长时旧代码会把整文件下完才下一块）。
      Object? upstreamError;
      final bodyDone = Completer<void>();
      state.bodyDone = bodyDone;
      void finishBody() {
        if (!bodyDone.isCompleted) bodyDone.complete();
      }

      late StreamSubscription<List<int>> sub;
      sub = body.listen(
        (chunk) {
          if (state.clientGone) return;
          final socket = state.socket!;
          // 诊断计数在字节进套接字前同步更新：声明
          // Content-Length 时客户端收到末字节即视为完成，
          // 若 cursor/lastError 等 bodyDone/flush 的 await
          // 之后才更新，snapshot 会读到上一块的 cursor
          // （Windows CI 实测 4 条精确 snapshot 断言因此
          // 挂，chunked 靠终止块同步收尾不受影响）。整块
          // 发满即视为已从上游错误恢复，清 lastError。
          stats.sentBytes += chunk.length;
          stats.cursor = cursor + sent;
          if (sent >= want) stats.lastError = 'none';
          try {
            if (state.chunked) {
              socket.add('${chunk.length.toRadixString(16)}\r\n'.codeUnits);
            }
            socket.add(chunk);
            if (state.chunked) socket.add('\r\n'.codeUnits);
          } catch (_) {
            state.onClientGone();
            return;
          }
          if (sent >= want) {
            unawaited(sub.cancel());
            finishBody();
            return;
          }
          // 背压：等套接字排空再收下一片；客户端已走时
          // flushSocket 靠断开信号解围，不挂死。
          sub.pause();
          unawaited(state.flushSocket().then((ok) {
            if (ok && !state.clientGone) sub.resume();
          }));
        },
        onError: (Object e) {
          upstreamError = e;
          finishBody();
        },
        onDone: finishBody,
        cancelOnError: true,
      );
      state.bodySub = sub;
      await bodyDone.future;
      state.bodySub = null;
      state.bodyDone = null;
      if (!state.clientGone) await state.flushSocket();
      if (state.clientGone) {
        stats.lastError = 'client-disconnect';
        return;
      }
      if (upstreamError != null) {
        // 上游中途断流/空闲超时：已声明 Content-Length 的
        // 响应若就此关闭，mpv 拿到截断文件报解码错误。
        // 从已发位置续拉下一块补齐（次数封顶），而不是
        // 把截断流交给解码器。sent 决定续拉位置，空块
        // 由下面 sent==0 分支封顶重试。只记异常类型。
        stats.lastError = upstreamError.runtimeType.toString();
      }
      final next = cursor + sent;
      stats.cursor = next;
      // 限速对账：实际转发与预留分块的差额补记/退还
      // （整文件 200 实际转发远超预留要补记欠账，后续
      // 拉取相应多等；短块/EOF 退还不白等）。
      if (pacer != null) {
        final diff = sent - span;
        if (diff > 0) {
          pacer.charge(diff);
        } else if (diff < 0) {
          pacer.refund(-diff);
        }
      }
      if ((endWanted != null && next > endWanted) ||
          (total != null && next >= total) ||
          (ignoredRange &&
              res.contentLength > 0 &&
              next >= res.contentLength)) {
        state.completedNormally = true;
        stats.lastError = 'none';
        return;
      }
      if (sent == 0) {
        // 一块都没发出去（断流或上游回空体干净 EOF）：
        // 同位置重拉封顶 3 次。旧逻辑空体 EOF 直接收尾，
        // 已声明 Content-Length 的响应被截断，mpv 拿到
        // 半截音轨报解码错误。真 EOF 时重拉会拿到 416
        // 走非首块状态码路径收尾，不会死循环。
        stats.emptyChunks++;
        if (++consecutiveFailures > 3) return;
      } else {
        consecutiveFailures = 0;
        if (sent < want) stats.continuations++;
        if (upstreamError == null) stats.lastError = 'none';
      }
      // 上游给了比请求少的数据（限块/截断）：只要位置在
      // 推进就续拉下一块，不假设 EOF——总长未知时误判
      // EOF 同样截断音轨。真 EOF 时下一块上游回 416，
      // 非首块状态码路径静默收尾。
      cursor = next;
    }
  }

  int? _totalOf(HttpClientResponse res) {
    final cr = res.headers.value('content-range');
    if (cr == null) return null;
    final m = RegExp(r'/(\d+)$').firstMatch(cr.trim());
    return m == null ? null : int.parse(m.group(1)!);
  }
}

class _UpstreamStatus implements Exception {
  _UpstreamStatus(this.statusCode);
  final int statusCode;
}
