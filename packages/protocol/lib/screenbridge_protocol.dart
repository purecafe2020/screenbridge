/// ScreenBridge Protocol v1 — Dart 侧数据模型。
///
/// 单一真源是同目录的 `protocol.json`。任何字段改动必须同步修改两处，
/// 并由 `test/protocol_conformance_test.dart` 拦截漂移。
library screenbridge_protocol;

// ---------------------------------------------------------------------------
// 常量
// ---------------------------------------------------------------------------

/// 协议族名。announce 里的 `sb` 字段应等于 1。
const String kProtocolName = 'screenbridge';

/// 协议主版本，对应 announce 的 `v` 与 `/v1/info` 的 `protocol`。
const int kProtocolVersion = 1;

/// UDP 发现端口。
const int kDiscoveryPort = 41234;

/// Host HTTP 默认端口。
const int kHttpDefaultPort = 8710;

/// MJPEG 流的分隔 boundary。
const String kMjpegBoundary = 'sbframe';

/// 能力位。
class Caps {
  static const String shot = 'shot';
  static const String mjpeg = 'mjpeg';
  static const String record = 'record';
}

/// HTTP 端点路径。
class SbPaths {
  static const String info = '/v1/info';
  static const String pair = '/v1/pair';
  static const String frame = '/v1/frame';
  static const String stream = '/v1/stream.mjpg';
  static const String recordStart = '/v1/record/start';
  static const String recordStop = '/v1/record/stop';
}

// ---------------------------------------------------------------------------
// 错误
// ---------------------------------------------------------------------------

/// 协议错误码。Client 必须按 code 分支，message 只用于展示。
enum SbErrorCode {
  pinRequired,
  pinMismatch,
  pinLocked,
  tokenInvalid,
  noCapture,
  monitorNotFound,
  badRequest,
  unsupported,
  internal,
  unknown;

  static SbErrorCode parse(String? raw) {
    switch (raw) {
      case 'PIN_REQUIRED':
        return SbErrorCode.pinRequired;
      case 'PIN_MISMATCH':
        return SbErrorCode.pinMismatch;
      case 'PIN_LOCKED':
        return SbErrorCode.pinLocked;
      case 'TOKEN_INVALID':
        return SbErrorCode.tokenInvalid;
      case 'NO_CAPTURE':
        return SbErrorCode.noCapture;
      case 'MONITOR_NOT_FOUND':
        return SbErrorCode.monitorNotFound;
      case 'BAD_REQUEST':
        return SbErrorCode.badRequest;
      case 'UNSUPPORTED':
        return SbErrorCode.unsupported;
      case 'INTERNAL':
        return SbErrorCode.internal;
      default:
        return SbErrorCode.unknown;
    }
  }

  String get wire => switch (this) {
        SbErrorCode.pinRequired => 'PIN_REQUIRED',
        SbErrorCode.pinMismatch => 'PIN_MISMATCH',
        SbErrorCode.pinLocked => 'PIN_LOCKED',
        SbErrorCode.tokenInvalid => 'TOKEN_INVALID',
        SbErrorCode.noCapture => 'NO_CAPTURE',
        SbErrorCode.monitorNotFound => 'MONITOR_NOT_FOUND',
        SbErrorCode.badRequest => 'BAD_REQUEST',
        SbErrorCode.unsupported => 'UNSUPPORTED',
        SbErrorCode.internal => 'INTERNAL',
        SbErrorCode.unknown => 'UNKNOWN',
      };

  /// 是否值得提示用户「去大屏上处理一下」。
  bool get actionableByUser =>
      this == SbErrorCode.noCapture || this == SbErrorCode.pinLocked;
}

class SbError {
  const SbError(this.code, this.message);

  final SbErrorCode code;
  final String message;

  /// 容错解析：Host 返回非标准结构时也能给出可读错误。
  static SbError fromJson(Object? body) {
    if (body is Map) {
      final err = body['error'];
      if (err is Map) {
        return SbError(
          SbErrorCode.parse(err['code'] as String?),
          (err['message'] as String?) ?? '未知错误',
        );
      }
    }
    return const SbError(SbErrorCode.unknown, 'Host 返回了无法识别的响应');
  }

  @override
  String toString() => 'SbError(${code.wire}: $message)';
}

class SbException implements Exception {
  const SbException(this.error, {this.statusCode});

  final SbError error;
  final int? statusCode;

  @override
  String toString() => 'SbException($statusCode) $error';
}

// ---------------------------------------------------------------------------
// 数据模型
// ---------------------------------------------------------------------------

class MonitorInfo {
  const MonitorInfo({
    required this.id,
    required this.label,
    required this.width,
    required this.height,
    this.scale = 1.0,
  });

  final int id;
  final String label;
  final int width;
  final int height;
  final double scale;

  factory MonitorInfo.fromJson(Map<String, dynamic> j) => MonitorInfo(
        id: (j['id'] as num?)?.toInt() ?? 0,
        label: (j['label'] as String?) ?? '显示器',
        width: (j['width'] as num?)?.toInt() ?? 0,
        height: (j['height'] as num?)?.toInt() ?? 0,
        scale: (j['scale'] as num?)?.toDouble() ?? 1.0,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        'width': width,
        'height': height,
        'scale': scale,
      };

  String get resolutionLabel => '${width}x$height';
}

/// UDP 广播包。同时用于 Host 的 announce 与 Client 的 probe。
class DeviceAnnounce {
  const DeviceAnnounce({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    this.v = kProtocolVersion,
    this.caps = const [Caps.shot],
    this.pairRequired = true,
    this.tls = false,
  });

  final int v;
  final String id;
  final String name;
  final String host;
  final int port;
  final List<String> caps;
  final bool pairRequired;
  final bool tls;

  bool get supportsMjpeg => caps.contains(Caps.mjpeg);
  bool get isCompatible => v == kProtocolVersion;

  Uri get baseUri => Uri(
        scheme: tls ? 'https' : 'http',
        host: host,
        port: port,
      );

  factory DeviceAnnounce.fromJson(Map<String, dynamic> j) => DeviceAnnounce(
        v: (j['v'] as num?)?.toInt() ?? 0,
        id: (j['id'] as String?) ?? '',
        name: (j['name'] as String?) ?? '未命名设备',
        host: (j['host'] as String?) ?? '',
        port: (j['port'] as num?)?.toInt() ?? kHttpDefaultPort,
        caps: ((j['caps'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        pairRequired: (j['pairRequired'] as bool?) ?? true,
        tls: (j['tls'] as bool?) ?? false,
      );

  Map<String, dynamic> toJson() => {
        'sb': 1,
        'v': v,
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'caps': caps,
        'pairRequired': pairRequired,
        'tls': tls,
      };

  /// Client 发出的探测包。
  static const Map<String, dynamic> probe = {'sb': 1, 'q': 'discover'};

  @override
  bool operator ==(Object other) =>
      other is DeviceAnnounce && other.id == id && other.host == host;

  @override
  int get hashCode => Object.hash(id, host);
}

class HostInfo {
  const HostInfo({
    required this.id,
    required this.name,
    required this.appVersion,
    required this.caps,
    required this.pairRequired,
    required this.tls,
    required this.monitors,
    this.protocol = kProtocolVersion,
  });

  final String id;
  final String name;
  final int protocol;
  final String appVersion;
  final List<String> caps;
  final bool pairRequired;
  final bool tls;
  final List<MonitorInfo> monitors;

  factory HostInfo.fromJson(Map<String, dynamic> j) => HostInfo(
        id: (j['id'] as String?) ?? '',
        name: (j['name'] as String?) ?? '未命名设备',
        protocol: (j['protocol'] as num?)?.toInt() ?? 0,
        appVersion: (j['appVersion'] as String?) ?? '',
        caps: ((j['caps'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        pairRequired: (j['pairRequired'] as bool?) ?? true,
        tls: (j['tls'] as bool?) ?? false,
        monitors: ((j['monitors'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => MonitorInfo.fromJson(Map<String, dynamic>.from(e)))
            .toList(growable: false),
      );

  MonitorInfo? monitorById(int? id) {
    if (monitors.isEmpty) return null;
    if (id == null) return monitors.first;
    for (final m in monitors) {
      if (m.id == id) return m;
    }
    return null;
  }
}

class PairResult {
  const PairResult({
    required this.token,
    required this.expiresIn,
    this.hostPub = '',
    this.fingerprint = '',
  });

  final String token;
  final int expiresIn;
  final String hostPub;
  final String fingerprint;

  factory PairResult.fromJson(Map<String, dynamic> j) => PairResult(
        token: (j['token'] as String?) ?? '',
        expiresIn: (j['expiresIn'] as num?)?.toInt() ?? 0,
        hostPub: (j['hostPub'] as String?) ?? '',
        fingerprint: (j['fingerprint'] as String?) ?? '',
      );
}
