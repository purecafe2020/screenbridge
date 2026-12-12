import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'desktop_bridge.dart';
import '../core/l10n.dart';
import 'watermark.dart';

/// 通过 mDNS 发现的一个 ADB 端点。
///
/// ADB 的无线调试有两个独立端口：
/// - `pair`  端用于首次配对（终端显示 6 位码）
/// - `connect` 端用于后续连接
/// 两者端口不同，不能混用。
class AdbDevice {
  const AdbDevice({
    required this.name,
    required this.host,
    required this.port,
    required this.kind,
    required this.service,
  });

  final String name;
  final String host;
  final int port;

  /// "pair" | "connect"
  final String kind;
  final String service;

  bool get isPairing => kind == 'pair';

  factory AdbDevice.fromMap(Map<Object?, Object?> m) => AdbDevice(
        name: (m['name'] as String?) ?? '',
        host: (m['host'] as String?) ?? '',
        port: (m['port'] as num?)?.toInt() ?? 0,
        kind: (m['kind'] as String?) ?? 'connect',
        service: (m['service'] as String?) ?? '',
      );

  String get endpoint => '$host:$port';

  /// 服务名里通常带设备型号，如 "adb-XXXX-YYYY" / "客厅电视"。
  String get displayName =>
      name.isEmpty ? endpoint : (service.contains('pairing') ? S.tr('{n}（配对）', {'n': name}) : name);
}

class AdbDiscovery {
  const AdbDiscovery({required this.status, required this.loading, required this.devices});

  final String status;
  final bool loading;
  final List<AdbDevice> devices;

  factory AdbDiscovery.fromMap(Map<Object?, Object?> m) => AdbDiscovery(
        status: (m['status'] as String?) ?? 'STOPPED',
        loading: (m['loading'] as bool?) ?? false,
        devices: ((m['devices'] as List?) ?? const [])
            .whereType<Map<Object?, Object?>>()
            .map(AdbDevice.fromMap)
            .toList(growable: false),
      );
}

class AdbDeviceInfo {
  const AdbDeviceInfo({
    required this.host,
    required this.port,
    required this.model,
    required this.brand,
    required this.androidVersion,
    required this.sdk,
    required this.abi,
    required this.resolution,
  });

  final String host;
  final int port;
  final String model;
  final String brand;
  final String androidVersion;
  final String sdk;
  final String abi;
  final String resolution;

  factory AdbDeviceInfo.fromMap(Map<Object?, Object?> m) => AdbDeviceInfo(
        host: m['host'] as String? ?? '',
        port: (m['port'] as num?)?.toInt() ?? 0,
        model: m['model'] as String? ?? '',
        brand: m['brand'] as String? ?? '',
        androidVersion: m['androidVersion'] as String? ?? '',
        sdk: m['sdk'] as String? ?? '',
        abi: m['abi'] as String? ?? '',
        resolution: m['resolution'] as String? ?? '',
      );
}

class SavedDevice {
  const SavedDevice({
    required this.host,
    required this.port,
    required this.name,
    required this.lastUsed,
    required this.key,
  });

  final String host;
  final int port;
  final String name;
  final int lastUsed;
  final String key;

  String get endpoint => '$host:$port';

  factory SavedDevice.fromMap(Map<Object?, Object?> m) => SavedDevice(
        host: m['host'] as String? ?? '',
        port: (m['port'] as num?)?.toInt() ?? 0,
        name: m['name'] as String? ?? '',
        lastUsed: (m['lastUsed'] as num?)?.toInt() ?? 0,
        key: m['key'] as String? ?? '',
      );
}

class AdbCapture {
  const AdbCapture({
    required this.path,
    required this.bytes,
    required this.elapsedMs,
    this.warning = '',
  });

  final String path;
  final int bytes;
  final int elapsedMs;
  final String warning;
}

class AdbConnectResult {
  const AdbConnectResult({required this.model, required this.diagnostics});

  final String model;
  final String diagnostics;

  factory AdbConnectResult.fromMap(Map<Object?, Object?> m) => AdbConnectResult(
        model: (m['model'] as String?) ?? '',
        diagnostics: (m['diagnostics'] as String?) ?? '',
      );
}

class AdbRecording {
  const AdbRecording({
    required this.path,
    required this.bytes,
    required this.durationMs,
    this.thumbnail = '',
    this.diagnostics = '',
  });

  final String path;
  final int bytes;
  final int durationMs;
  final String thumbnail;
  final String diagnostics;

  factory AdbRecording.fromMap(Map<Object?, Object?> m) => AdbRecording(
        path: m['path'] as String? ?? '',
        bytes: (m['bytes'] as num?)?.toInt() ?? 0,
        durationMs: (m['durationMs'] as num?)?.toInt() ?? 0,
        thumbnail: m['thumbnail'] as String? ?? '',
        diagnostics: m['diagnostics'] as String? ?? '',
      );
}

class AdbException implements Exception {
  const AdbException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Flutter 侧对原生 ADB 桥的封装。
class AdbBridge {
  static const MethodChannel _channel = MethodChannel('io.screenbridge/adb');
  static final DesktopBridge _desktop = DesktopBridge.instance;
  static bool get _onDesktop => Platform.isWindows;

  Future<void> startDiscovery() async {
    if (_onDesktop) return; // 桌面首版用手动 IP
    await _call(() => _channel.invokeMethod('startDiscovery'));
  }

  Future<void> stopDiscovery() async {
    if (_onDesktop) return;
    await _call(() => _channel.invokeMethod('stopDiscovery'));
  }

  Future<AdbDiscovery> devices() async {
    if (_onDesktop) {
      return const AdbDiscovery(status: 'DESKTOP', loading: false, devices: []);
    }
    final raw = await _call<Map<Object?, Object?>>(() => _channel.invokeMethod('devices'));
    return AdbDiscovery.fromMap(raw);
  }

  Future<void> pair(String host, int port, String code) async {
    if (_onDesktop) {
      try {
        await _desktop.pair(host, port, code);
        return;
      } on DesktopBridgeException catch (e) {
        throw AdbException(e.message);
      }
    }
    await _call(() => _channel.invokeMethod('pair', {
          'host': host,
          'port': port,
          'code': code,
        }));
  }

  /// 连接成功后返回设备型号与本次尝试记录（便于排查端口填错等问题）。
  Future<AdbConnectResult> connect(String host, int port) async {
    if (_onDesktop) {
      try {
        final model = await _desktop.connect(host, port);
        return AdbConnectResult(
          model: model,
          diagnostics: S.tr('桌面端直连 {h}:{p} 成功', {'h': host, 'p': '$port'}),
        );
      } on DesktopBridgeException catch (e) {
        throw AdbException(e.message);
      }
    }
    final raw = await _call<Map<Object?, Object?>>(() => _channel.invokeMethod('connect', {
          'host': host,
          'port': port,
        }));
    return AdbConnectResult.fromMap(raw);
  }

  Future<void> disconnect() async {
    if (_onDesktop) {
      await _desktop.disconnect();
      return;
    }
    await _call(() => _channel.invokeMethod('disconnect'));
  }

  Future<AdbDeviceInfo> deviceInfo() async {
    if (_onDesktop) {
      try {
        final info = await _desktop.info();
        return AdbDeviceInfo(
          host: (info['host'] as String?) ?? '',
          port: 0,
          model: (info['model'] as String?) ?? '',
          brand: '',
          androidVersion: '',
          sdk: '',
          abi: '',
          resolution: '',
        );
      } on DesktopBridgeException catch (e) {
        throw AdbException(e.message);
      }
    }
    final raw = await _call<Map<Object?, Object?>>(() => _channel.invokeMethod('deviceInfo'));
    return AdbDeviceInfo.fromMap(raw);
  }

  Future<Map<String, Object?>> shell(String command) async {
    if (_onDesktop) {
      try {
        final output = await _desktop.shell(command);
        return {'exitCode': 0, 'output': output};
      } on DesktopBridgeException catch (e) {
        throw AdbException(e.message);
      }
    }
    final raw = await _call<Map<Object?, Object?>>(() => _channel.invokeMethod('shell', {
          'command': command,
        }));
    return {
      'exitCode': (raw['exitCode'] as num?)?.toInt() ?? -1,
      'output': raw['output'] as String? ?? '',
    };
  }

  Future<AdbCapture> capture() async {
    if (_onDesktop) {
      try {
        return await _markedCapture(await _desktop.capture());
      } on DesktopBridgeException catch (e) {
        throw AdbException(e.message);
      }
    }
    final raw = await _call<Map<Object?, Object?>>(
      () => _channel.invokeMethod('captureToLocalFile'),
    );
    return _markedCapture(raw);
  }

  /// 统一给截图打浅水印，替代原来的手动加水印页面。
  Future<AdbCapture> _markedCapture(Map<Object?, Object?> raw) async {
    var path = (raw['path'] as String?) ?? '';
    var bytes = (raw['bytes'] as num?)?.toInt() ?? 0;

    final source = File(path);
    if (source.existsSync()) {
      final marked = await Watermark.apply(await source.readAsBytes());
      final out = File(
        '${source.parent.path}${Platform.pathSeparator}'
        'sb_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await out.writeAsBytes(marked);
      path = out.path;
      bytes = marked.length;
    }

    return AdbCapture(
      path: path,
      bytes: bytes,
      elapsedMs: (raw['elapsedMs'] as num?)?.toInt() ?? 0,
      warning: (raw['warning'] as String?) ?? '',
    );
  }

  Future<SavedDevice?> lastDevice() async {
    if (_onDesktop) return null; // 桌面端设备记忆留到下一版
    // 原生侧可能返回 null（从未连接过设备），不能走 _call 的空值检查
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('lastDevice');
      if (raw == null || raw.isEmpty) return null;
      return SavedDevice.fromMap(raw);
    } on PlatformException catch (e) {
      throw AdbException(_humanize(e.message));
    }
  }

  Future<List<SavedDevice>> savedDevices() async {
    if (_onDesktop) return const [];
    final raw = await _call<List<Object?>>(
      () => _channel.invokeMethod('savedDevices'),
    );
    return raw
        .whereType<Map<Object?, Object?>>()
        .map(SavedDevice.fromMap)
        .toList(growable: false);
  }

  /// 开始录制，返回本次最长可录秒数（screenrecord 上限 180 秒）。
  Future<int> startRecording() async {
    if (_onDesktop) {
      throw AdbException(S.tr('桌面版暂不支持录屏，请用手机端'));
    }
    final raw = await _call<Map<Object?, Object?>>(
      () => _channel.invokeMethod('recordStart'),
    );
    return (raw['maxSeconds'] as num?)?.toInt() ?? 180;
  }

  Future<AdbRecording> stopRecording() async {
    if (_onDesktop) {
      throw AdbException(S.tr('桌面版暂不支持录屏'));
    }
    final raw = await _call<Map<Object?, Object?>>(
      () => _channel.invokeMethod('recordStop'),
    );
    return AdbRecording.fromMap(raw);
  }

  Future<bool> isRecording() async {
    if (_onDesktop) return false;
    final raw = await _call<Map<Object?, Object?>>(
      () => _channel.invokeMethod('recordStatus'),
    );
    return (raw['recording'] as bool?) ?? false;
  }

  /// 录屏环境诊断：把电视端 screenrecord 的可用性带回来
  Future<String> recordProbe() async {
    if (_onDesktop) return S.tr('桌面版暂不支持录屏');
    final raw = await _call<Map<Object?, Object?>>(
      () => _channel.invokeMethod('recordProbe'),
    );
    return (raw['diagnostics'] as String?) ?? '';
  }

  // —— 电视画面推流（v0.18）：screenrecord 裸 H.264 字节流 ——
  // 原生侧用 exec: 服务读 screenrecord --output-format=h264 的输出，
  // 经 EventChannel 把字节块送到 Dart，由 Dart 侧 FLV 封装 + RTMP 推流。
  // 注意 screenrecord 单次上限 180 秒，原生侧会自动续起（见 AdbBridge.kt），
  // 续起瞬间可能有短暂画面停顿，属已知限制，界面会如实提示。

  static const EventChannel _tvStreamChannel =
      EventChannel('io.screenbridge/adb_tv_stream');

  /// 电视画面 H.264 字节流（Annex-B）。订阅前先调 [tvStreamStart]。
  Stream<Uint8List> tvStreamBytes() {
    return _tvStreamChannel
        .receiveBroadcastStream()
        .map((e) => e is Uint8List ? e : Uint8List.fromList((e as List).cast<int>()));
  }

  Future<void> tvStreamStart({int bitRate = 4000000}) async {
    if (_onDesktop) {
      throw AdbException(S.tr('桌面版暂不支持电视推流，请用手机端'));
    }
    await _call(() => _channel.invokeMethod('tvStreamStart', {
          'bitRate': bitRate,
        }));
  }

  Future<void> tvStreamStop() async {
    if (_onDesktop) return;
    try {
      await _channel.invokeMethod('tvStreamStop');
    } catch (_) {}
  }

  Future<void> forgetDevice(String key) async {
    if (_onDesktop) return;
    await _call(() => _channel.invokeMethod('forgetDevice', {'key': key}));
  }

  /// 用系统播放器全屏打开视频（Android）或在资源管理器中定位（桌面）
  Future<void> openExternal(String path) async {
    if (_onDesktop) {
      await Process.start('explorer', ['/select,', path]);
      return;
    }
    await _call(() => _channel.invokeMethod('openFile', {'path': path}));
  }

  /// 解码本地视频分段（TS）的一帧，返回 JPEG 路径。
  Future<String> decodeVideoFrame(String path) async {
    if (_onDesktop) {
      throw AdbException(S.tr('桌面版暂不支持源流截图，请用手机端'));
    }
    final raw = await _call<Map<Object?, Object?>>(
      () => _channel.invokeMethod('decodeVideoFrame', {'path': path}),
    );
    return (raw['path'] as String?) ?? '';
  }

  Future<void> installApk(String path) async {
    if (_onDesktop) {
      throw AdbException(S.tr('桌面版更新请手动下载安装包'));
    }
    await _call(() => _channel.invokeMethod('installApk', {'path': path}));
  }

  Future<T> _call<T>(Future<T?> Function() action) async {
    try {
      final value = await action();
      if (value == null) {
        throw AdbException(S.tr('原生侧没有返回结果'));
      }
      return value;
    } on PlatformException catch (e) {
      throw AdbException(_humanize(e.message));
    } on MissingPluginException {
      throw AdbException(S.tr('ADB 桥未加载（请确认在 Android 设备上运行）'));
    }
  }

  String _humanize(String? raw) {
    final m = raw ?? S.tr('未知错误');
    if (m.contains('Connection refused')) return S.tr('连接被拒绝：电视的无线调试是否已开启？');
    if (m.contains('timeout') || m.contains('Timeout')) return S.tr('连接超时：请确认手机与电视在同一 Wi-Fi');
    if (m.contains('unauthorized') || m.contains(S.tr('未在电视上点'))) {
      return S.tr('设备未授权：请在电视上点「允许调试」');
    }
    if (m.contains('Failed to authenticate')) return S.tr('认证失败：配对码不正确或已过期');
    return m;
  }
}
