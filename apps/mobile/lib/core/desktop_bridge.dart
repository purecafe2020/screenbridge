import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import '../core/l10n.dart';
import 'app_data.dart';

/// Windows 桌面端的 ADB 桥。
///
/// 不写 C++ 插件：启动一个 Java 进程复用 Kadb 的 JVM target，
/// Flutter 通过 localhost HTTP 调它。Android 端的原生代码完全不受影响。
class DesktopBridge {
  DesktopBridge._();

  static final DesktopBridge instance = DesktopBridge._();

  Process? _process;
  String? _base;
  Future<void>? _starting;

  bool get isAvailable => Platform.isWindows;

  /// 确保 Java 桥已启动。幂等，多个调用共用同一次启动。
  Future<void> shutdown() async {
    final p = _process;
    _process = null;
    _base = null;
    _starting = null;
    if (p != null) {
      try {
        p.kill();
      } catch (_) {}
    }
  }

  Future<void> ensureStarted() {
    final existing = _starting;
    if (existing != null) return existing;
    if (_base != null) return Future.value();

    _starting = _start();
    return _starting!;
  }

  Future<void> _start() async {
    final java = _findJava();
    final out = _findBridgeOut();
    if (java == null || out == null) {
      throw DesktopBridgeException(
        S.tr('找不到 Java 21 或桥接层。请先运行 desktop/bridge/build-bridge.ps1，并确保 JDK 21 可通过 JAVA_HOME 找到。')
      );
    }

    // 选一个空闲端口
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();

    _process = await Process.start(java, [
      '-cp',
      '$out${Platform.pathSeparator};$out${Platform.pathSeparator}*',
      'io.screenbridge.bridge.SbBridge',
      '$port',
    ]);

    _base = 'http://127.0.0.1:$port';

    // 等桥接层打印 READY
    final completer = Completer<void>();
    final timer = Timer(const Duration(seconds: 15), () {
      if (!completer.isCompleted) {
        completer.completeError(DesktopBridgeException(S.tr('Java 桥启动超时')));
      }
    });

    // Java 在中文 Windows 上按系统编码输出，UTF-8 严格解码会崩；容错即可
    _process!.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
      if (line.startsWith('READY') && !completer.isCompleted) {
        completer.complete();
      }
    });
    _process!.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((line) {
      stderr.writeln('[sb-bridge] $line');
    });
    _process!.exitCode.then((code) {
      _process = null;
      _base = null;
      _starting = null;
      if (!completer.isCompleted) {
        completer.completeError(
          DesktopBridgeException(S.tr('Java 桥退出，退出码 {c}', {'c': '$code'})),
        );
      }
    });

    try {
      await completer.future;
    } finally {
      timer.cancel();
    }
  }

  Future<void> pair(String host, int port, String code) async {
    await ensureStarted();
    await _get('/pair', {'host': host, 'port': '$port', 'code': code});
  }

  /// 桌面首版不支持：mDNS 发现（用手动 IP 代替）
  Future<List<Map<String, Object?>>> devices() async => const [];

  Future<String> connect(String host, int port) async {
    await ensureStarted();
    final r = await _get('/connect', {'host': host, 'port': '$port'});
    return r.isEmpty ? '' : r;
  }

  Future<void> disconnect() async {
    if (_base == null) return;
    await _get('/disconnect');
  }

  Future<String> shell(String command) async {
    await ensureStarted();
    final raw = await _get('/shell', {'cmd': command});
    return utf8.decode(base64Decode(raw));
  }

  Future<Map<String, Object?>> info() async {
    await ensureStarted();
    final raw = await _get('/info');
    final parts = raw.split('|');
    return {
      'host': parts.isNotEmpty ? parts[0] : '',
      'model': parts.length > 1 ? parts[1] : '',
    };
  }

  /// 返回截图文件路径（PNG 字节由 Java 解码后 base64 传回）。
  Future<Map<String, Object?>> capture() async {
    await ensureStarted();
    final raw = await _get('/capture');
    final bytes = base64Decode(raw);

    final dir = await AppData.createTemp('screenbridge_desktop_');
    final file = File('${dir.path}${Platform.pathSeparator}capture.png');
    await file.writeAsBytes(bytes);

    return {
      'path': file.path,
      'bytes': bytes.length,
      'elapsedMs': 0,
      'warning': bytes.length < 20000
          ? S.tr('画面接近纯色，可能是受 DRM 保护的内容（软件无法截取）')
          : '',
    };
  }

  Future<String> _get(String path, [Map<String, String>? query]) async {
    final base = _base;
    if (base == null) throw DesktopBridgeException(S.tr('桥未启动'));

    final uri = Uri.parse('$base$path').replace(
      queryParameters: query?.isEmpty == true ? null : query,
    );

    late final http.Response res;
    try {
      res = await http.get(uri).timeout(const Duration(seconds: 30));
    } on TimeoutException {
      throw DesktopBridgeException(S.tr('ADB 操作超时（设备不在线或未授权？）'));
    }

    final body = res.body;
    final i = body.indexOf('|');
    if (i < 0) throw DesktopBridgeException(S.tr('桥返回了异常格式：{b}', {'b': body}));
    final status = body.substring(0, i);
    final payload = body.substring(i + 1);
    if (status == 'ERR') throw DesktopBridgeException(payload);
    return payload;
  }

  /// 工作区便携 JDK 21 优先 → JAVA_HOME → PATH 里的 java。
  /// 不能先看 JAVA_HOME：很多机器上它指向 JDK 17，而 Kadb 需要 21。
  String? _findJava() {
    final workspace = _workspaceRoot();
    if (workspace != null) {
      final jdkDir = Directory('$workspace${Platform.pathSeparator}.jdk21');
      if (jdkDir.existsSync()) {
        for (final d in jdkDir.listSync().whereType<Directory>()) {
          final p = '${d.path}${Platform.pathSeparator}bin${Platform.pathSeparator}java.exe';
          if (File(p).existsSync()) return p;
        }
      }
    }

    final fromEnv = Platform.environment['JAVA_HOME'];
    if (fromEnv != null) {
      final p = '$fromEnv${Platform.pathSeparator}bin${Platform.pathSeparator}java.exe';
      if (File(p).existsSync()) return p;
    }
    return 'java'; // 交给 PATH
  }

  String? _findBridgeOut() {
    // 发布包里桥接层放在 exe 同级的 bridge/ 目录
    for (final root in _searchRoots()) {
      final bundled = '${root.path}${Platform.pathSeparator}bridge';
      if (File('$bundled${Platform.pathSeparator}kadb-jvm-1.3.0.jar')
          .existsSync()) {
        return bundled;
      }
    }

    // 开发环境：从当前目录和 exe 目录分别向上找 desktop/bridge/out
    for (final root in _searchRoots()) {
      var dir = root;
      for (var i = 0; i < 12; i++) {
        final candidate = '${dir.path}${Platform.pathSeparator}desktop'
            '${Platform.pathSeparator}bridge${Platform.pathSeparator}out';
        if (File('$candidate${Platform.pathSeparator}kadb-jvm-1.3.0.jar')
            .existsSync()) {
          return candidate;
        }
        if (dir.parent.path == dir.path) break;
        dir = dir.parent;
      }
    }
    return null;
  }

  List<Directory> _searchRoots() => [
        Directory.current,
        Directory(Platform.resolvedExecutable).parent,
      ];

  String? _workspaceRoot() {
    for (final root in _searchRoots()) {
      var dir = root;
      for (var i = 0; i < 12; i++) {
        if (dir.path.endsWith('Loomy Workspace')) return dir.path;
        if (dir.parent.path == dir.path) break;
        dir = dir.parent;
      }
    }
    return null;
  }
}

class DesktopBridgeException implements Exception {
  const DesktopBridgeException(this.message);

  final String message;

  @override
  String toString() => message;
}
