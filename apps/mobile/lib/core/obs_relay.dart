import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// OBS 交付原型：本地回环中继。
///
/// 解析出的源流常带签名与请求头（Referer/UA），直链贴进 OBS
/// 往往播不了或很快过期。这里在 127.0.0.1 起一个只监听回环的
/// HTTP 服务，带上请求头代理上游，OBS 用「媒体源」填本地地址
/// 即可；场景、录制、多平台推流交给 OBS，不再自建直播间。
/// HLS 清单里的分片/子清单地址重写回本地中继，请求头才跟得上。
/// 只绑回环、不对外暴露；停用即关服务。
class ObsRelay {
  ObsRelay._(this._server, this.sourceUrl, this.headers);

  final HttpServer _server;
  final String sourceUrl;
  final Map<String, String> headers;

  int get port => _server.port;

  /// 给 OBS 媒体源填的本地地址。
  String get obsUrl => 'http://127.0.0.1:$port/stream';

  static Future<ObsRelay> start({
    required String sourceUrl,
    Map<String, String> headers = const {},
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final relay = ObsRelay._(server, sourceUrl, headers);
    server.listen(relay._handle);
    return relay;
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    try {
      final target = req.uri.path == '/seg'
          ? (req.uri.queryParameters['u'] ?? '')
          : sourceUrl;
      if (target.isEmpty) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }
      final client = HttpClient();
      try {
        final up = await client.getUrl(Uri.parse(target));
        headers.forEach(up.headers.set);
        final range = req.headers.value(HttpHeaders.rangeHeader);
        if (range != null) up.headers.set(HttpHeaders.rangeHeader, range);
        final resp = await up.close();
        req.response.statusCode = resp.statusCode;
        final ct = resp.headers.contentType;
        if (ct != null) req.response.headers.contentType = ct;
        for (final h in [
          HttpHeaders.contentRangeHeader,
          HttpHeaders.acceptRangesHeader,
        ]) {
          final v = resp.headers.value(h);
          if (v != null) req.response.headers.set(h, v);
        }
        final isPlaylist = target.contains('.m3u8') ||
            (ct?.mimeType.contains('mpegurl') ?? false);
        if (isPlaylist && resp.statusCode == HttpStatus.ok) {
          final body = await resp.transform(utf8.decoder).join();
          req.response.write(rewritePlaylist(body, target, port));
        } else {
          await resp.pipe(req.response);
          return;
        }
      } finally {
        client.close(force: true);
      }
    } catch (_) {
      try {
        req.response.statusCode = HttpStatus.badGateway;
      } catch (_) {}
    }
    try {
      await req.response.close();
    } catch (_) {}
  }

  /// HLS 清单重写：分片/子清单/密钥地址改为本地中继地址，
  /// 相对地址先按清单 URL 解析。纯函数，可单测。
  static String rewritePlaylist(String body, String playlistUrl, int port) {
    final base = Uri.parse(playlistUrl);
    String relay(String ref) {
      final abs = base.resolve(ref.trim()).toString();
      return 'http://127.0.0.1:$port/seg?u=${Uri.encodeQueryComponent(abs)}';
    }

    return body.split('\n').map((line) {
      final t = line.trim();
      if (t.isEmpty) return line;
      if (!t.startsWith('#')) return relay(t);
      // #EXT-X-KEY / #EXT-X-MEDIA / #EXT-X-MAP 的 URI="..."
      return line.replaceAllMapped(
        RegExp(r'URI="([^"]+)"'),
        (m) => 'URI="${relay(m.group(1)!)}"',
      );
    }).join('\n');
  }
}
