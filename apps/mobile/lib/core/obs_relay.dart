import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// OBS 交付：本地回环中继，固定地址一键交付。
///
/// 解析出的源流常带签名与请求头（Referer/UA），直链贴进 OBS
/// 往往播不了或很快过期。这里在 127.0.0.1 起一个只监听回环的
/// HTTP 服务，带上请求头代理上游，OBS 用「媒体源」填本地地址
/// 即可；场景、录制、多平台推流交给 OBS，不再自建直播间。
/// HLS 清单里的分片/子清单地址重写回本地中继，请求头才跟得上。
/// 只绑回环、不对外暴露；停用即关服务。
///
/// 地址固定为 [fixedObsUrl]，OBS 里填一次以后不用改：换频道
/// 只换上游源（[swapSource]），中继与地址都不动。固定端口被
/// 占用时（旧实例未退 / 别的软件占了）退到系统分配的临时
/// 端口，并如实标记 [portFallback]，界面展示实际地址，绝不
/// 让用户把失效的固定地址贴进 OBS。
class ObsRelay {
  ObsRelay._(
    this._server, {
    required String sourceUrl,
    required Map<String, String> headers,
    required String sourceName,
    required this.requestedPort,
    required this.occupiedByOwnRelay,
  })  : _sourceUrl = sourceUrl,
        _headers = headers,
        _sourceName = sourceName;

  /// 固定端口：OBS 媒体源地址填一次，之后换频道不用改。
  static const int fixedPort = 18923;

  /// 固定交付地址（端口未被占用时的实际地址）。
  static const String fixedObsUrl = 'http://127.0.0.1:$fixedPort/stream';

  /// /ping 身份标记：区分「固定端口被自家旧中继占着」与
  /// 「被别的软件占着」，界面提示才能说实话。
  static const String pingMarker = 'screenbridge-obs-relay';

  final HttpServer _server;

  /// 启动时希望绑的端口（默认 [fixedPort]，测试可注入）。
  final int requestedPort;

  /// 固定端口被占用且占用者是自家旧中继（/ping 标记命中）。
  /// 本实例的中继照常在临时端口工作；旧实例那条地址仍由
  /// 旧实例供源，本实例不去抢、不远程改它的源。
  final bool occupiedByOwnRelay;

  String _sourceUrl;
  Map<String, String> _headers;
  String _sourceName;

  /// 当前上游源地址（换源后即新地址）。
  String get sourceUrl => _sourceUrl;

  /// 当前上游请求头。
  Map<String, String> get headers => _headers;

  /// 当前交付的频道名（界面常驻状态展示）。
  String get sourceName => _sourceName;

  int get port => _server.port;

  /// 给 OBS 媒体源填的本地地址（实际端口，占用回退时如实变）。
  String get obsUrl => 'http://127.0.0.1:$port/stream';

  /// 希望的端口没绑上、退到了临时端口。
  bool get portFallback => requestedPort != 0 && port != requestedPort;

  /// 原地换源：中继不停、OBS 地址不变，下一个请求就走新上游。
  /// 正在传输的请求用的是换源前快照，自然收尾，不串源。
  void swapSource({
    required String sourceUrl,
    Map<String, String> headers = const {},
    String sourceName = '',
  }) {
    _sourceUrl = sourceUrl;
    _headers = headers;
    _sourceName = sourceName;
  }

  static Future<ObsRelay> start({
    required String sourceUrl,
    Map<String, String> headers = const {},
    String sourceName = '',
    int port = fixedPort,
  }) async {
    HttpServer server;
    var ownRelay = false;
    // Windows 的 SO_REUSEADDR 允许第二个监听者绑上已被占用的
    // 端口（与 POSIX 不同），光靠 bind 抛错判断占用在 Windows
    // 上会失效：两个中继同端口、OBS 随机命中一个。故固定端口
    // 先探活，探到占用直接走回退，不尝试硬绑。
    if (port != 0 && await _portOccupied(port)) {
      ownRelay = await _probeOwnRelay(port);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final relay = ObsRelay._(
        server,
        sourceUrl: sourceUrl,
        headers: headers,
        sourceName: sourceName,
        requestedPort: port,
        occupiedByOwnRelay: ownRelay,
      );
      server.listen(relay._handle);
      return relay;
    }
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException {
      if (port == 0) rethrow;
      // 固定端口被占：先探明占用者身份再回退临时端口，
      // 界面才能如实提示（旧交付未退 vs 别的软件占用）。
      ownRelay = await _probeOwnRelay(port);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    }
    final relay = ObsRelay._(
      server,
      sourceUrl: sourceUrl,
      headers: headers,
      sourceName: sourceName,
      requestedPort: port,
      occupiedByOwnRelay: ownRelay,
    );
    server.listen(relay._handle);
    return relay;
  }

  /// 固定端口是否已被监听：能连上即占用（不发 HTTP，
  /// 占用者是不是自家由 [_probeOwnRelay] 再判）。
  static Future<bool> _portOccupied(int port) async {
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 300),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 探固定端口上是不是自家旧中继（GET /ping 看标记）。
  /// 别的软件可能不响应或慢响应，短超时后一律按「别的软件」算。
  static Future<bool> _probeOwnRelay(int port) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 800);
    try {
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:$port/ping'))
          .timeout(const Duration(milliseconds: 800));
      final resp = await req.close().timeout(const Duration(milliseconds: 800));
      final body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(milliseconds: 800));
      return resp.statusCode == HttpStatus.ok && body.contains(pingMarker);
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    if (req.uri.path == '/ping') {
      req.response.headers.contentType = ContentType.text;
      req.response.write('$pingMarker\n$_sourceName');
      await req.response.close();
      return;
    }
    // 请求开始即快照当前源：换源只影响下一个请求，
    // 正在传的分片不会一半旧源一半新源。
    final sourceUrl = _sourceUrl;
    final headers = _headers;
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
