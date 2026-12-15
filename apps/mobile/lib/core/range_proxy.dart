import 'dart:async';
import 'dart:io';

/// 有界 Range 本地代理：googlevideo（尤其 ANDROID 客户端签发）
/// 地址只认有界 Range，mpv/ffmpeg 的开放式 bytes=0- 请求被
/// 403/空响应（真机 2026-12-15：有界探针 206、开放探针空、
/// 播放器 403）。本代理在 loopback 上把 mpv 的请求翻译成
/// 一连串 ≤4MiB 的有界 Range 上游请求并流式转发，mpv 看到
/// 的是普通本地 HTTP 流。只绑 127.0.0.1、随机端口、token
/// 路径，不对外提供服务。

const int kRangeProxyChunkBytes = 4 * 1024 * 1024;

/// 是否需要走有界 Range 代理的主机（纯函数）。
bool needsBoundedRangeProxy(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return host == 'googlevideo.com' || host.endsWith('.googlevideo.com');
}

/// 解析 Range 头（纯函数）：返回 (start, end?)，无/非法返回 null。
(int, int?)? parseRangeHeader(String? header) {
  if (header == null) return null;
  final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(header.trim());
  if (m == null) return null;
  final start = int.parse(m.group(1)!);
  final endRaw = m.group(2)!;
  return (start, endRaw.isEmpty ? null : int.parse(endRaw));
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

class _Entry {
  _Entry(this.url, this.headers);
  final String url;
  final Map<String, String> headers;
}

class BoundedRangeProxy {
  BoundedRangeProxy._();
  static final BoundedRangeProxy instance = BoundedRangeProxy._();

  HttpServer? _server;
  final Map<String, _Entry> _entries = {};
  int _seq = 0;

  /// 注册上游地址，返回 loopback 播放地址。失败返回原地址。
  Future<String> register(String url, Map<String, String> headers) async {
    try {
      if (_server == null) {
        _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        _server!.listen(_handle, onError: (_) {});
      }
      final token = '${DateTime.now().microsecondsSinceEpoch}-${_seq++}';
      _entries[token] = _Entry(url, Map.of(headers));
      // 只留最近几条，旧频道地址不堆积
      while (_entries.length > 8) {
        _entries.remove(_entries.keys.first);
      }
      return 'http://127.0.0.1:${_server!.port}/$token';
    } catch (_) {
      return url;
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final token = req.uri.pathSegments.isEmpty ? '' : req.uri.pathSegments.first;
    final entry = _entries[token];
    if (entry == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final range = parseRangeHeader(req.headers.value('range'));
    var start = range?.$1 ?? 0;
    final endWanted = range?.$2;
    final client = HttpClient();
    try {
      var first = true;
      while (true) {
        final chunkEnd = endWanted == null
            ? start + kRangeProxyChunkBytes - 1
            : (start + kRangeProxyChunkBytes - 1 < endWanted
                ? start + kRangeProxyChunkBytes - 1
                : endWanted);
        final up = await client.getUrl(Uri.parse(entry.url));
        entry.headers.forEach(up.headers.set);
        up.headers.set('Range', 'bytes=$start-$chunkEnd');
        final res = await up.close();
        if (res.statusCode != 200 && res.statusCode != 206) {
          if (first) {
            req.response.statusCode = res.statusCode;
          }
          await res.drain<void>().catchError((_) {});
          break;
        }
        // 总长从 Content-Range: bytes a-b/total 取
        int? total;
        final cr = res.headers.value('content-range');
        if (cr != null) {
          final m = RegExp(r'/(\d+)$').firstMatch(cr.trim());
          if (m != null) total = int.parse(m.group(1)!);
        }
        if (first) {
          req.response.statusCode =
              range == null ? HttpStatus.ok : HttpStatus.partialContent;
          final ct = res.headers.contentType;
          if (ct != null) req.response.headers.contentType = ct;
          req.response.headers.set('Accept-Ranges', 'bytes');
          if (total != null) {
            final last = endWanted == null || endWanted >= total
                ? total - 1
                : endWanted;
            req.response.headers.contentLength = last - start + 1;
            if (range != null) {
              req.response.headers
                  .set('Content-Range', 'bytes $start-$last/$total');
            }
          }
          first = false;
          if (req.method == 'HEAD') {
            await res.drain<void>().catchError((_) {});
            break;
          }
        }
        var sent = 0;
        await for (final data in res) {
          sent += data.length;
          req.response.add(data);
        }
        await req.response.flush();
        final next = start + sent;
        if (sent == 0) break;
        if (endWanted != null && next > endWanted) break;
        if (total != null && next >= total) break;
        // 上游给了比请求少的数据且无总长：视为结束
        if (total == null && sent < chunkEnd - start + 1) break;
        start = next;
      }
    } catch (_) {
      // 客户端断开/上游失败：静默收尾，mpv 侧按断流处理
    } finally {
      client.close(force: true);
      try {
        await req.response.close();
      } catch (_) {}
    }
  }
}
