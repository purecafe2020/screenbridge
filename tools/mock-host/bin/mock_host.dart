// ScreenBridge mock-host
//
// 一个纯 Dart 编写的假 Host，实现 Protocol v1 的最小闭环：
//   UDP 发现广播 / GET /v1/info / POST /v1/pair / GET /v1/frame / GET /v1/stream.mjpg
//
// 用途：
//   1. 客户端（Flutter）开发时无需真机，随时可跑。
//   2. CI 里跑端到端契约测试。
//   3. 本地测带宽与延迟基线（画面是动态的，可肉眼确认"是否真的在动"）。
//
// 注意：本进程只用于开发自测，不是产品 Host。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:screenbridge_mock_host/png_writer.dart';

const int kDiscoveryPort = 41234;
const String kMjpegBoundary = 'sbframe';

Future<void> main(List<String> args) async {
  final cfg = _Config.parse(args);

  final banner = StringBuffer()
    ..writeln('==============================================')
    ..writeln('  ScreenBridge mock-host')
    ..writeln('==============================================')
    ..writeln('  device : ${cfg.name}')
    ..writeln('  PIN    : ${cfg.pin}   <-- 客户端配对时输入');
  print(banner.toString());

  final host = _MockHost(cfg);
  await host.start();

  print('  HTTP   : http://${host.localIp}:${cfg.port}');
  print('  discover: UDP ${cfg.host == '0.0.0.0' ? '*' : host.localIp}:$kDiscoveryPort '
      '(every ${cfg.announceMs}ms)');
  print('  frame  : ${cfg.width}x${cfg.height} dynamic test pattern');
  print('');
  print('  self-test: curl -s "http://127.0.0.1:${cfg.port}/v1/info"');
  print('  press Ctrl+C to exit.');
  print('');

  // 优雅退出
  ProcessSignal.sigint.watch().listen((_) async {
    print('\n正在关闭…');
    await host.stop();
    exit(0);
  });
}

class _Config {
  _Config({
    required this.name,
    required this.port,
    required this.pin,
    required this.width,
    required this.height,
    required this.fps,
    required this.announceMs,
    required this.host,
  });

  final String name;
  final int port;
  final String pin;
  final int width;
  final int height;
  final int fps;
  final int announceMs;
  final String host;

  static _Config parse(List<String> args) {
    final map = <String, String>{};
    for (var i = 0; i < args.length; i++) {
      final a = args[i];
      if (!a.startsWith('--')) continue;
      final key = a.substring(2);
      final hasValue = i + 1 < args.length && !args[i + 1].startsWith('--');
      map[key] = hasValue ? args[++i] : 'true';
    }
    return _Config(
      name: map['name'] ?? 'Mock TV',
      port: int.tryParse(map['port'] ?? '') ?? 8710,
      pin: map['pin'] ?? '123456',
      width: int.tryParse(map['width'] ?? '') ?? 1280,
      height: int.tryParse(map['height'] ?? '') ?? 720,
      fps: int.tryParse(map['fps'] ?? '') ?? 30,
      announceMs: int.tryParse(map['announce-ms'] ?? '') ?? 2000,
      host: map['host'] ?? '0.0.0.0',
    );
  }
}

class _MockHost {
  _MockHost(this.cfg) {
    _deviceId = _randomHex(8);
  }

  final _Config cfg;

  late final String _deviceId;

  HttpServer? _http;
  RawDatagramSocket? _udp;
  Timer? _announceTimer;

  final Map<String, DateTime> _tokens = {};
  final Random _rand = Random();

  int _frameSeq = 0;
  int _pinFailures = 0;
  DateTime? _pinLockedUntil;

  String localIp = '127.0.0.1';

  Future<void> start() async {
    localIp = await _detectLocalIp();

    // --- HTTP ---
    _http = await HttpServer.bind(InternetAddress.anyIPv4, cfg.port);
    _http!.listen(_handle);

    // --- UDP 发现 ---
    _udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, kDiscoveryPort);
    _udp!
      ..broadcastEnabled = true
      ..listen(_onUdp);

    _announce();
    _announceTimer = Timer.periodic(
      Duration(milliseconds: cfg.announceMs),
      (_) => _announce(),
    );
  }

  Future<void> stop() async {
    _announceTimer?.cancel();
    _udp?.close();
    await _http?.close(force: true);
  }

  // -------------------------------------------------------------------------
  // 发现
  // -------------------------------------------------------------------------

  Map<String, dynamic> get _announcePayload => {
        'sb': 1,
        'v': 1,
        'id': _deviceId,
        'name': cfg.name,
        'host': localIp,
        'port': cfg.port,
        'caps': ['shot', 'mjpeg'],
        'pairRequired': true,
        'tls': false,
      };

  void _onUdp(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final dg = _udp!.receive();
    if (dg == null) return;
    try {
      final msg = jsonDecode(utf8.decode(dg.data));
      if (msg is Map && msg['sb'] == 1 && msg['q'] == 'discover') {
        // 收到探测，立即单播回应，降低客户端首屏等待
        _sendAnnounce(dg.address, dg.port);
      }
    } catch (_) {
      // 非本协议报文，忽略
    }
  }

  void _announce() {
    try {
      _sendAnnounce(InternetAddress('255.255.255.255'), kDiscoveryPort);
    } catch (_) {
      // 某些 Windows 环境不允许广播，忽略
    }
  }

  void _sendAnnounce(InternetAddress to, int port) {
    final bytes = utf8.encode(jsonEncode(_announcePayload));
    try {
      _udp?.send(bytes, to, port);
    } catch (_) {}
  }

  // -------------------------------------------------------------------------
  // HTTP 路由
  // -------------------------------------------------------------------------

  Future<void> _handle(HttpRequest req) async {
    try {
      await _route(req);
    } catch (e, st) {
      stderr.writeln('[mock-host] 处理 ${req.uri} 失败: $e\n$st');
      await _sendError(req, HttpStatus.internalServerError, 'INTERNAL', '$e');
    }
  }

  Future<void> _route(HttpRequest req) async {
    final path = req.uri.path;

    // 允许跨源，便于浏览器里直接调试
    req.response.headers.set('Access-Control-Allow-Origin', '*');
    req.response.headers.set('Access-Control-Allow-Headers', '*');

    if (req.method == 'OPTIONS') {
      req.response.statusCode = 204;
      await req.response.close();
      return;
    }

    switch (path) {
      case '/v1/info':
        return _sendJson(req, {
          'id': _deviceId,
          'name': cfg.name,
          'protocol': 1,
          'appVersion': '0.1.0-mock',
          'caps': ['shot', 'mjpeg'],
          'pairRequired': true,
          'tls': false,
          'monitors': [
            {
              'id': 0,
              'label': '主屏',
              'width': cfg.width,
              'height': cfg.height,
              'scale': 1.0,
            },
          ],
        });

      case '/v1/pair':
        return _handlePair(req);

      case '/v1/frame':
        if (!_authorized(req)) {
          return _sendError(req, 401, 'TOKEN_INVALID', '令牌无效或已过期');
        }
        return _handleFrame(req);

      case '/v1/stream.mjpg':
        if (!_authorized(req)) {
          return _sendError(req, 401, 'TOKEN_INVALID', '令牌无效或已过期');
        }
        return _handleStream(req);

      case '/v1/record/start':
      case '/v1/record/stop':
        return _sendError(req, 501, 'UNSUPPORTED', 'M2 能力，mock-host 未实现');

      case '/':
        req.response.headers.contentType =
            ContentType('text', 'plain', charset: 'utf-8');
        req.response.write('ScreenBridge mock-host\n'
            'GET /v1/info  POST /v1/pair  GET /v1/frame  GET /v1/stream.mjpg\n'
            'PIN: ${cfg.pin}\n');
        await req.response.close();
        return;

      default:
        return _sendError(req, 404, 'BAD_REQUEST', '未知路径 $path');
    }
  }

  // -------------------------------------------------------------------------
  // 配对
  // -------------------------------------------------------------------------

  Future<void> _handlePair(HttpRequest req) async {
    if (req.method != 'POST') {
      return _sendError(req, 405, 'BAD_REQUEST', '请使用 POST');
    }

    if (_pinLockedUntil != null && DateTime.now().isBefore(_pinLockedUntil!)) {
      final secs = _pinLockedUntil!.difference(DateTime.now()).inSeconds + 1;
      return _sendError(req, 423, 'PIN_LOCKED', '错误次数过多，请 $secs 秒后重试');
    }

    Map<String, dynamic> body;
    try {
      final raw = await utf8.decoder.bind(req).join();
      body = raw.isEmpty ? {} : Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return _sendError(req, 400, 'BAD_REQUEST', '请求体不是合法 JSON');
    }

    final pin = (body['pin'] as String?)?.trim() ?? '';
    if (pin.isEmpty) {
      return _sendError(req, 400, 'PIN_REQUIRED', '请提供 PIN');
    }
    if (pin != cfg.pin) {
      _pinFailures++;
      if (_pinFailures >= 5) {
        _pinLockedUntil = DateTime.now().add(const Duration(minutes: 5));
        _pinFailures = 0;
        return _sendError(req, 423, 'PIN_LOCKED', '错误次数过多，锁定 5 分钟');
      }
      return _sendError(req, 401, 'PIN_MISMATCH', 'PIN 不正确');
    }

    _pinFailures = 0;
    final token = _randomHex(32);
    const expiresIn = 86400;
    _tokens[token] = DateTime.now().add(const Duration(seconds: expiresIn));

    final clientName =
        (body['client'] is Map) ? (body['client']['name'] as String?) : null;
    print('[pair] 客户端 "${clientName ?? '未知'}" 配对成功');

    await _sendJson(req, {
      'token': token,
      'expiresIn': expiresIn,
      'hostPub': '',
      'fingerprint': _randomHex(8),
    });
  }

  bool _authorized(HttpRequest req) {
    final auth = req.headers.value('authorization') ?? '';
    if (!auth.startsWith('Bearer ')) return false;
    final token = auth.substring(7).trim();
    final exp = _tokens[token];
    if (exp == null) return false;
    if (DateTime.now().isAfter(exp)) {
      _tokens.remove(token);
      return false;
    }
    return true;
  }

  // -------------------------------------------------------------------------
  // 截图
  // -------------------------------------------------------------------------

  Future<void> _handleFrame(HttpRequest req) async {
    final scale = double.tryParse(req.uri.queryParameters['scale'] ?? '') ?? 1.0;
    final w = (cfg.width * scale.clamp(0.1, 1.0)).round();
    final h = (cfg.height * scale.clamp(0.1, 1.0)).round();

    final ts = DateTime.now().millisecondsSinceEpoch;
    final bytes = PngWriter.testPattern(
      width: w,
      height: h,
      seq: _frameSeq++,
      timestampMs: ts,
    );

    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType = ContentType('image', 'png');
    res.headers.set('X-SB-Width', '$w');
    res.headers.set('X-SB-Height', '$h');
    res.headers.set('X-SB-Ts', '$ts');
    res.headers.set('X-SB-Seq', '${_frameSeq}');
    res.headers.set('X-SB-Mock', '1'); // 提示：这是 mock 出的 PNG
    res.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
  }

  // -------------------------------------------------------------------------
  // MJPEG 流
  // -------------------------------------------------------------------------

  Future<void> _handleStream(HttpRequest req) async {
    final q = req.uri.queryParameters;
    final fps = (int.tryParse(q['fps'] ?? '') ?? cfg.fps).clamp(1, 60);
    final scale = (double.tryParse(q['scale'] ?? '') ?? 1.0).clamp(0.1, 1.0);
    final w = (cfg.width * scale).round();
    final h = (cfg.height * scale).round();

    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType =
        ContentType('multipart', 'x-mixed-replace', parameters: {
      'boundary': kMjpegBoundary,
    });
    res.headers.set('Cache-Control', 'no-store, no-cache, must-revalidate');
    res.headers.set('Pragma', 'no-cache');

    var closed = false;
    res.done.catchError((_) {}).whenComplete(() => closed = true);

    final frameInterval = Duration(microseconds: (1000000 / fps).floor());
    final stopwatch = Stopwatch()..start();

    try {
      while (!closed) {
        final ts = DateTime.now().millisecondsSinceEpoch;
        final bytes = PngWriter.testPattern(
          width: w,
          height: h,
          seq: _frameSeq++,
          timestampMs: ts,
        );

        res.add(utf8.encode('--$kMjpegBoundary\r\n'));
        res.add(utf8.encode('Content-Type: image/png\r\n'));
        res.add(utf8.encode('Content-Length: ${bytes.length}\r\n'));
        res.add(utf8.encode('X-SB-Ts: $ts\r\n'));
        res.add(utf8.encode('X-SB-Seq: $_frameSeq\r\n'));
        res.add(utf8.encode('\r\n'));
        res.add(bytes);
        res.add(utf8.encode('\r\n'));
        await res.flush();

        final elapsed = stopwatch.elapsed;
        final wait = frameInterval - elapsed;
        if (wait > Duration.zero) await Future<void>.delayed(wait);
        stopwatch.reset();
      }
    } catch (_) {
      // 客户端断开，正常结束
    } finally {
      try {
        await res.close();
      } catch (_) {}
    }
  }

  // -------------------------------------------------------------------------
  // 工具
  // -------------------------------------------------------------------------

  Future<void> _sendJson(HttpRequest req, Map<String, dynamic> data) async {
    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType =
        ContentType('application', 'json', charset: 'utf-8');
    final body = utf8.encode(jsonEncode(data));
    res.contentLength = body.length;
    res.add(body);
    await res.close();
  }

  Future<void> _sendError(
      HttpRequest req, int status, String code, String message) async {
    final res = req.response;
    res.statusCode = status;
    res.headers.contentType =
        ContentType('application', 'json', charset: 'utf-8');
    final body =
        utf8.encode(jsonEncode({'error': {'code': code, 'message': message}}));
    res.contentLength = body.length;
    res.add(body);
    await res.close();
  }

  String _randomHex(int bytes) {
    final b = List<int>.generate(bytes, (_) => _rand.nextInt(256));
    return b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();
  }

  /// 虚拟网卡名特征。它们同样落在 192.168.x 段，只按私有网段筛选会挑错，
  /// 导致手机上根本连不到这个 IP（典型症状：Host 显示 192.168.137.1 之类的地址）。
  static final RegExp _virtualIface = RegExp(
    r'(vEthernet|Hyper-V|WSL|VMware|VirtualBox|Loopback|TAP|Tailscale|ZeroTier|Docker)',
    caseSensitive: false,
  );

  Future<String> _detectLocalIp() async {
    final candidates = <String>[];

    try {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final i in ifaces) {
        final isVirtual = _virtualIface.hasMatch(i.name);
        for (final a in i.addresses) {
          final s = a.address;
          final isPrivate = s.startsWith('192.168.') ||
              s.startsWith('10.') ||
              RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(s);
          if (isPrivate) {
            // 真实物理网卡优先排在虚拟网卡前面
            if (isVirtual) {
              candidates.add(s);
            } else {
              candidates.insert(0, s);
            }
          }
        }
      }
    } catch (_) {}

    if (candidates.isNotEmpty) return candidates.first;
    return '127.0.0.1';
  }
}
