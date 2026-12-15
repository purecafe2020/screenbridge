import 'dart:async';
import 'dart:io';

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
/// - 单块上游瞬态失败（5xx/429/连接重置/403）同块重试一次，
///   403 时换 `&range=` 参数形态（googlevideo 认的另一种
///   有界请求形状，合并下载已验证）。
/// - 首块小（快速出画/seek 响应）、后续大块（吞吐）；
///   addStream 背压转发，不在内存里堆整块。
/// - 上游连接/空闲超时：上游挂死时及时收尾让 mpv 走
///   备选链，而不是无限缓冲。

const int kRangeProxyChunkBytes = 4 * 1024 * 1024;
const int kRangeProxyFirstChunkBytes = 512 * 1024;

/// 是否需要走有界 Range 代理的主机（纯函数）。
bool needsBoundedRangeProxy(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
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

class _Entry {
  _Entry(this.url, this.headers, this.proxyUrl);
  final String url;
  final Map<String, String> headers;

  /// 上游出口代理（与 mpv 原本的系统代理决策一致）；null 直连。
  final String? proxyUrl;
}

class BoundedRangeProxy {
  BoundedRangeProxy({
    this.chunkBytes = kRangeProxyChunkBytes,
    this.firstChunkBytes = kRangeProxyFirstChunkBytes,
    this.maxEntries = 16,
    this.upstreamIdleTimeout = const Duration(seconds: 20),
  });

  static final BoundedRangeProxy instance = BoundedRangeProxy();

  final int chunkBytes;
  final int firstChunkBytes;
  final int maxEntries;
  final Duration upstreamIdleTimeout;

  HttpServer? _server;
  final Map<String, _Entry> _entries = {};
  int _seq = 0;

  /// 注册上游地址，返回 loopback 播放地址。失败返回原地址。
  /// [proxyUrl] 为上游出口代理（系统代理决策结果），
  /// 与 mpv 直连时本应走的出口保持一致。
  Future<String> register(String url, Map<String, String> headers,
      {String? proxyUrl}) async {
    try {
      if (_server == null) {
        _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        _server!.listen(_handle, onError: (_) {});
      }
      final token = '${DateTime.now().microsecondsSinceEpoch}-${_seq++}';
      _entries[token] =
          _Entry(url, sanitizedProxyHeaders(headers), proxyUrl);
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

  /// 发一块上游有界请求。403/5xx/429/连接失败时同块重试
  /// 一次（403 换 &range= 参数形态）。返回响应或 null。
  Future<HttpClientResponse?> _fetchChunk(
    HttpClient client,
    _Entry entry,
    int start,
    int chunkEnd,
  ) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final useParam = attempt == 1;
        final url =
            useParam ? rangeParamUrl(entry.url, start, chunkEnd) : entry.url;
        final up = await client.getUrl(Uri.parse(url));
        entry.headers.forEach(up.headers.set);
        if (!useParam) up.headers.set('Range', 'bytes=$start-$chunkEnd');
        final res = await up.close().timeout(const Duration(seconds: 15));
        if (res.statusCode == 200 || res.statusCode == 206) return res;
        final retryable = res.statusCode == 403 ||
            res.statusCode == 429 ||
            res.statusCode >= 500;
        await res.drain<void>().catchError((_) {});
        if (!retryable || attempt == 1) {
          // 把状态码带回去由调用方呈现（首块时）
          throw _UpstreamStatus(res.statusCode);
        }
      } on _UpstreamStatus {
        rethrow;
      } catch (_) {
        if (attempt == 1) rethrow;
        // 连接重置等瞬态：换参数形态再试一次
      }
    }
    return null;
  }

  Future<void> _serve(HttpRequest req, _Entry entry, HttpClient client,
      RangeRequest? range) async {
    // 后缀 Range 要先知道总长：探一块 0-0 拿 Content-Range。
    int? start;
    int? endWanted;
    if (range is SpanRange) {
      start = range.start;
      endWanted = range.end;
    } else if (range is SuffixRange) {
      final probe = await _fetchChunk(client, entry, 0, 0);
      if (probe == null) return;
      final total = _totalOf(probe);
      await probe.drain<void>().catchError((_) {});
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
    while (true) {
      final size = first ? firstChunkBytes : chunkBytes;
      final chunkEnd = endWanted == null
          ? cursor + size - 1
          : (cursor + size - 1 < endWanted
              ? cursor + size - 1
              : endWanted);
      final HttpClientResponse? res;
      try {
        res = await _fetchChunk(client, entry, cursor, chunkEnd);
      } on _UpstreamStatus catch (e) {
        if (first) {
          req.response.statusCode = e.statusCode;
          if (e.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
            // 总长未知时至少表明区间不可满足
            req.response.headers.set('Content-Range', 'bytes */*');
          }
        }
        return;
      }
      if (res == null) return;
      // 206 必须从 cursor 起：上游若回了错位区间（忽略
      // Range 起点却报 206），照单全收会把错位字节拼进
      // 音轨，解码器中途报 Error decoding audio。错位块
      // 整块丢弃、同位置重拉，封顶后收尾。
      final crStart = res.statusCode == 206
          ? contentRangeStart(res.headers.value('content-range'))
          : null;
      if (crStart != null && crStart != cursor) {
        await res.drain<void>().catchError((_) {});
        if (++consecutiveFailures > 3) return;
        continue;
      }
      final total = _totalOf(res);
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
            (res.statusCode == 200 &&
                    res.contentLength > chunkEnd - cursor + 1
                ? (skipBytes > 0
                    ? res.contentLength
                    : cursor + res.contentLength)
                : -1);
        req.response.statusCode =
            range == null ? HttpStatus.ok : HttpStatus.partialContent;
        final ct = res.headers.contentType;
        if (ct != null) req.response.headers.contentType = ct;
        req.response.headers.set('Accept-Ranges', 'bytes');
        if (effectiveTotal > 0) {
          final last = endWanted == null || endWanted >= effectiveTotal
              ? effectiveTotal - 1
              : endWanted;
          if (last < cursor) {
            req.response.statusCode =
                HttpStatus.requestedRangeNotSatisfiable;
            req.response.headers
                .set('Content-Range', 'bytes */$effectiveTotal');
            await res.drain<void>().catchError((_) {});
            return;
          }
          req.response.headers.contentLength = last - cursor + 1;
          if (range != null) {
            req.response.headers
                .set('Content-Range', 'bytes $cursor-$last/$effectiveTotal');
          }
        }
        first = false;
        if (req.method == 'HEAD') {
          await res.drain<void>().catchError((_) {});
          return;
        }
      }
      var sent = 0;
      var toSkip = skipBytes;
      // 整文件 200：一次转发完请求区间，不逐块重下跳读。
      // 部分 200（参数形态）：响应体就是本块，want=块长。
      final want = ignoredRange
          ? ((endWanted ??
                      (res.contentLength > 0
                          ? res.contentLength - 1
                          : chunkEnd)) -
                  cursor +
                  1)
          : chunkEnd - cursor + 1;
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
      try {
        // 手动转发而非 addStream：addStream 遇上游错误会
        // 直接关闭响应，续拉补齐无从谈起；手动 add 保持
        // 响应打开，断流后从已发位置续下一块。
        await for (final chunk in body) {
          req.response.add(chunk);
        }
        await req.response.flush();
      } catch (_) {
        // 上游中途断流/空闲超时：已声明 Content-Length 的
        // 响应若就此关闭，mpv 拿到截断文件报解码错误。
        // 从已发位置续拉下一块补齐（次数封顶），而不是
        // 把截断流交给解码器。sent 决定续拉位置，空块
        // 由下面 sent==0 分支封顶重试。
      }
      final next = cursor + sent;
      if (endWanted != null && next > endWanted) return;
      if (total != null && next >= total) return;
      if (ignoredRange && res.contentLength > 0 && next >= res.contentLength) {
        return;
      }
      if (sent == 0) {
        // 一块都没发出去（断流或上游回空体干净 EOF）：
        // 同位置重拉封顶 3 次。旧逻辑空体 EOF 直接收尾，
        // 已声明 Content-Length 的响应被截断，mpv 拿到
        // 半截音轨报解码错误。真 EOF 时重拉会拿到 416
        // 走非首块状态码路径收尾，不会死循环。
        if (++consecutiveFailures > 3) return;
      } else {
        consecutiveFailures = 0;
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
