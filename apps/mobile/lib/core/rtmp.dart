import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'l10n.dart';

/// RTMP 推流目标：用户自己直播间的服务器地址 + 推流码（stream key）。
///
/// 安全约定（合规与防泄漏）：
/// - 推流码只存在于内存与输入框，**不落盘、不写日志、界面脱敏显示**；
///   持久化的只有服务器地址（见 live_push.dart 的 PushTargetStore）。
/// - App 不内置任何平台的推流地址模板之外的账号通道：地址与码
///   全部由用户从自己直播间后台复制填写。
class RtmpTarget {
  const RtmpTarget({
    required this.scheme, // rtmp | rtmps
    required this.host,
    required this.port,
    required this.app,
    required this.streamKey,
  });

  final String scheme;
  final String host;
  final int port;
  final String app;
  final String streamKey;

  bool get secure => scheme == 'rtmps';

  /// connect 命令的 tcUrl：不含推流码，可安全展示。
  String get tcUrl => '$scheme://$host:$port/$app';

  /// 脱敏展示：推流码永不明文出现在界面/日志里。
  String get masked => '$tcUrl/••••••';

  @override
  String toString() => masked;
}

class RtmpTargetException implements Exception {
  const RtmpTargetException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 推流连接失败友好分类（纯函数）：TLS 握手/证书失败
/// 给可行动提示（查 rtmps 地址/端口/服务器证书），
/// 不把 HandshakeException 原文甩给用户；绝不建议
/// 跳过证书校验。
String friendlyRtmpConnectError(Object e, {bool secure = false}) {
  final s = '$e'.toLowerCase();
  if (e is HandshakeException ||
      e is TlsException ||
      s.contains('handshake') ||
      s.contains('certificate')) {
    return S.tr(
        '推流服务器 TLS 握手失败：请检查 rtmps:// 地址与端口是否正确、服务器证书是否有效；本工具不会跳过证书校验。');
  }
  if (e is SocketException) {
    return S.tr('连不上推流服务器：{e}', {'e': e.message});
  }
  return '$e';
}

/// 解析用户填写的推流目标。
///
/// 两种填法都接受：
/// 1. 服务器地址 `rtmp://host/app` + 单独填推流码（B 站后台就是这种）；
/// 2. 完整地址 `rtmp://host/app/推流码`，推流码栏留空（YouTube 常见
///    的「服务器 + 密钥」拼好后粘贴）。
/// 推流码栏非空时以它为准（完整地址里多出的路径段并入 app 名，
/// 因为有些平台 app 名本身带斜杠）。
RtmpTarget parseRtmpTarget(String serverUrl, String streamKey) {
  final raw = serverUrl.trim();
  final key = streamKey.trim();
  if (raw.isEmpty) {
    throw RtmpTargetException(S.tr('请填写推流服务器地址'));
  }
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.host.isEmpty) {
    throw RtmpTargetException(S.tr('推流服务器地址格式不对，应形如 rtmp://服务器/应用名'));
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'rtmp' && scheme != 'rtmps') {
    throw RtmpTargetException(S.tr('只支持 rtmp:// 或 rtmps:// 推流地址'));
  }
  final segments =
      uri.pathSegments.where((s) => s.isNotEmpty).toList(growable: false);
  if (segments.isEmpty) {
    throw RtmpTargetException(S.tr('推流地址缺少应用名，应形如 rtmp://服务器/应用名'));
  }
  String app;
  String effectiveKey;
  if (key.isNotEmpty) {
    app = segments.join('/');
    effectiveKey = key;
  } else if (segments.length >= 2) {
    app = segments.sublist(0, segments.length - 1).join('/');
    effectiveKey = segments.last;
  } else {
    throw RtmpTargetException(S.tr('请填写推流码（在你直播间后台获取）'));
  }
  // 查询串属于推流码的一部分（部分平台密钥带 ?token=...），保留。
  if (uri.hasQuery && key.isEmpty) {
    effectiveKey = '$effectiveKey?${uri.query}';
  }
  return RtmpTarget(
    scheme: scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : (scheme == 'rtmps' ? 443 : 1935),
    app: app,
    streamKey: effectiveKey,
  );
}

/// AMF0 编码（RTMP 命令消息用到的子集：number / boolean / string /
/// null / object）。纯函数，可测。
Uint8List amf0Encode(List<Object?> values) {
  final out = BytesBuilder();
  for (final v in values) {
    _amf0Write(out, v);
  }
  return out.toBytes();
}

void _amf0Write(BytesBuilder out, Object? v) {
  if (v == null) {
    out.addByte(0x05);
  } else if (v is bool) {
    out.add([0x01, v ? 1 : 0]);
  } else if (v is num) {
    out.addByte(0x00);
    final b = ByteData(8)..setFloat64(0, v.toDouble());
    out.add(b.buffer.asUint8List());
  } else if (v is String) {
    final bytes = utf8.encode(v);
    if (bytes.length <= 0xFFFF) {
      out.addByte(0x02);
      out.add([(bytes.length >> 8) & 0xff, bytes.length & 0xff]);
    } else {
      out.addByte(0x0C);
      out.add(_u32(bytes.length));
    }
    out.add(bytes);
  } else if (v is Map<String, Object?>) {
    out.addByte(0x03);
    v.forEach((k, value) {
      final kb = utf8.encode(k);
      out.add([(kb.length >> 8) & 0xff, kb.length & 0xff]);
      out.add(kb);
      _amf0Write(out, value);
    });
    out.add([0x00, 0x00, 0x09]);
  } else {
    throw ArgumentError('unsupported AMF0 value: ${v.runtimeType}');
  }
}

List<int> _u32(int v) =>
    [(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff];

/// AMF0 解码（只解命令响应里用到的类型；解不动的尾巴直接停）。
List<Object?> amf0Decode(Uint8List data) {
  final reader = _Amf0Reader(data);
  final out = <Object?>[];
  while (reader.hasMore) {
    final v = reader.readValue();
    if (v == _Amf0Reader.stop) break;
    out.add(v);
  }
  return out;
}

class _Amf0Reader {
  _Amf0Reader(this.data);
  final Uint8List data;
  int _pos = 0;
  static const Object stop = Object();

  bool get hasMore => _pos < data.length;

  Object? readValue() {
    if (_pos >= data.length) return stop;
    final type = data[_pos++];
    switch (type) {
      case 0x00: // number
        if (_pos + 8 > data.length) return stop;
        final v = ByteData.sublistView(data, _pos, _pos + 8).getFloat64(0);
        _pos += 8;
        return v;
      case 0x01: // boolean
        if (_pos >= data.length) return stop;
        return data[_pos++] != 0;
      case 0x02: // string
        return _readString(_readU16());
      case 0x0C: // long string
        return _readString(_readU32());
      case 0x05: // null
      case 0x06: // undefined
        return null;
      case 0x03: // object
      case 0x08: // ECMA array（先读 4 字节计数，再按 object 解）
        if (type == 0x08) _pos += 4;
        final map = <String, Object?>{};
        while (_pos + 2 <= data.length) {
          final klen = _readU16();
          if (klen == 0) {
            _pos += 1; // object end marker 0x09
            break;
          }
          final k = _readString(klen);
          if (k is! String) return stop;
          final v = readValue();
          if (v == stop) return stop;
          map[k] = v;
        }
        return map;
      case 0x0A: // strict array
        final n = _readU32();
        final list = <Object?>[];
        for (var i = 0; i < n; i++) {
          final v = readValue();
          if (v == stop) return stop;
          list.add(v);
        }
        return list;
      default:
        return stop;
    }
  }

  int _readU16() {
    if (_pos + 2 > data.length) return 0;
    final v = (data[_pos] << 8) | data[_pos + 1];
    _pos += 2;
    return v;
  }

  int _readU32() {
    if (_pos + 4 > data.length) return 0;
    final v = ByteData.sublistView(data, _pos, _pos + 4).getUint32(0);
    _pos += 4;
    return v;
  }

  Object? _readString(int len) {
    if (len < 0 || _pos + len > data.length) return stop;
    final s = utf8.decode(data.sublist(_pos, _pos + len),
        allowMalformed: true);
    _pos += len;
    return s;
  }
}

/// RTMP chunk 编码：把一条消息切成 chunk 流（fmt0 首块 + fmt3 续块）。
/// 纯函数，可测。chunkSize 必须与已告知服务器的一致。
Uint8List rtmpChunkEncode({
  required int chunkStreamId,
  required int messageTypeId,
  required int messageStreamId,
  required int timestampMs,
  required Uint8List payload,
  int chunkSize = 4096,
}) {
  final out = BytesBuilder();
  final ts = timestampMs < 0 ? 0 : timestampMs;
  final extended = ts >= 0xFFFFFF;
  // fmt0 基本头：csid 2..63 单字节（我们用到的都在此范围）
  out.addByte(chunkStreamId & 0x3F);
  final tsField = extended ? 0xFFFFFF : ts;
  out.add([(tsField >> 16) & 0xff, (tsField >> 8) & 0xff, tsField & 0xff]);
  out.add([
    (payload.length >> 16) & 0xff,
    (payload.length >> 8) & 0xff,
    payload.length & 0xff,
  ]);
  out.addByte(messageTypeId);
  // message stream id 小端
  out.add([
    messageStreamId & 0xff,
    (messageStreamId >> 8) & 0xff,
    (messageStreamId >> 16) & 0xff,
    (messageStreamId >> 24) & 0xff,
  ]);
  if (extended) out.add(_u32(ts));

  var offset = 0;
  while (offset < payload.length) {
    final n = min(chunkSize, payload.length - offset);
    out.add(Uint8List.sublistView(payload, offset, offset + n));
    offset += n;
    if (offset < payload.length) {
      out.addByte(0xC0 | (chunkStreamId & 0x3F)); // fmt3
      if (extended) out.add(_u32(ts));
    }
  }
  if (payload.isEmpty) {
    // 空消息也要有一个 chunk 体占位（实际不会发空媒体消息）
  }
  return out.toBytes();
}

/// 推流会话阶段（纯状态机，界面与编排共用，可测）。
enum PushPhase { idle, connecting, live, stopping, error }

class PushStateMachine {
  PushPhase phase = PushPhase.idle;
  String? errorMessage;

  bool get canStart =>
      phase == PushPhase.idle || phase == PushPhase.error;
  bool get canStop =>
      phase == PushPhase.connecting || phase == PushPhase.live;
  bool get isActive => canStop || phase == PushPhase.stopping;

  void beginConnect() {
    if (!canStart) {
      throw StateError('cannot start push from $phase');
    }
    phase = PushPhase.connecting;
    errorMessage = null;
  }

  void markLive() {
    if (phase != PushPhase.connecting) {
      throw StateError('cannot go live from $phase');
    }
    phase = PushPhase.live;
  }

  void beginStop() {
    if (!canStop) return;
    phase = PushPhase.stopping;
  }

  void markStopped() {
    phase = PushPhase.idle;
  }

  void markError(String message) {
    phase = PushPhase.error;
    errorMessage = message;
  }
}

/// 全局推流互斥登记：电视推流 / 转推 / 无人播单推流同时只允许
/// 一路（带宽与服务器连接都只够一路，也避免用户误开两路）。
class PushActivity {
  PushActivity._();
  static Object? _owner;
  static bool get busy => _owner != null;
  static bool claim(Object owner) {
    if (_owner != null && !identical(_owner, owner)) return false;
    _owner = owner;
    return true;
  }

  static void release(Object owner) {
    if (identical(_owner, owner)) _owner = null;
  }
}

/// 一条从服务器收到的 RTMP 消息。
class _RtmpMessage {
  const _RtmpMessage(this.typeId, this.streamId, this.timestamp, this.payload);
  final int typeId;
  final int streamId;
  final int timestamp;
  final Uint8List payload;
}

/// RTMP 发布端（自研实现，协议为公开规范，无第三方代码）。
///
/// 只做「推」：握手 → connect → createStream → publish → 发送
/// FLV 音视频消息。不做播放、不做账号登录；地址与推流码全部来自
/// 用户自己的直播间。失败如实抛错，绝不假装已开播。
class RtmpPublisher {
  RtmpPublisher(this.target, {this.chunkSize = 4096});

  final RtmpTarget target;
  final int chunkSize;

  Socket? _socket;
  StreamSubscription<Uint8List>? _sub;
  final _incoming = BytesBuilder();
  final _waiters = <Completer<_RtmpMessage>>[];
  final _pending = <_RtmpMessage>[];
  // chunk 解析状态：csid → (消息类型, 流 id, 时间戳, 总长, 已收)
  final Map<int, _ChunkState> _chunkStates = {};
  int _peerChunkSize = 128;
  int _streamId = 0;
  bool _closed = false;

  int bytesSent = 0;
  bool get isClosed => _closed || _socket == null;
  DateTime? liveSince;

  static const int _csidControl = 2;
  static const int _csidCommand = 3;
  static const int _csidAudio = 4;
  static const int _csidVideo = 6;

  /// 连接并完成 publish 握手；成功返回时服务器已接受推流。
  Future<void> connectAndPublish({
    Duration timeout = const Duration(seconds: 15),
  }) async {
    _closed = false;
    try {
      _socket = target.secure
          ? await SecureSocket.connect(target.host, target.port,
              timeout: timeout)
          : await Socket.connect(target.host, target.port, timeout: timeout);
    } on HandshakeException catch (e) {
      throw RtmpTargetException(friendlyRtmpConnectError(e, secure: target.secure));
    } on TlsException catch (e) {
      throw RtmpTargetException(friendlyRtmpConnectError(e, secure: target.secure));
    } on SocketException catch (e) {
      throw RtmpTargetException(
          S.tr('连不上推流服务器：{e}', {'e': e.message}));
    }
    _socket!.setOption(SocketOption.tcpNoDelay, true);
    _sub = _socket!.listen(
      _onData,
      onError: (Object e) => _failAll('$e'),
      onDone: () => _failAll(S.tr('推流连接被服务器关闭')),
    );
    try {
      await _handshake().timeout(timeout);
      // 告知服务器我们的 chunk 大小 + 窗口确认大小
      _sendMessage(_csidControl, 1, 0, 0, _u32Bytes(chunkSize));
      _sendMessage(_csidControl, 5, 0, 0, _u32Bytes(2500000));
      _sendCommand(0, [
        'connect',
        1,
        {
          'app': target.app,
          'type': 'nonprivate',
          'flashVer': 'FMLE/3.0 (compatible; ScreenBridge)',
          'tcUrl': target.tcUrl,
        },
      ]);
      await _waitCommand(
        (v) => v.length >= 2 && v[0] == '_result' && v[1] == 1,
        timeout,
        S.tr('服务器拒绝了连接（检查推流地址与应用名）'),
        errorTxn: 1,
      );
      // 部分平台（B 站/YouTube）期望先 releaseStream + FCPublish，
      // 不认的服务器会回 _error，忽略即可。
      _sendCommand(0, ['releaseStream', 2, null, target.streamKey]);
      _sendCommand(0, ['FCPublish', 3, null, target.streamKey]);
      _sendCommand(0, ['createStream', 4, null]);
      final created = await _waitCommand(
        (v) => v.length >= 4 && v[0] == '_result' && v[1] == 4,
        timeout,
        S.tr('服务器创建推流通道失败'),
        errorTxn: 4,
      );
      final sid = created[3];
      _streamId = sid is num ? sid.toInt() : 1;
      _sendCommand(_streamId, ['publish', 0, null, target.streamKey, 'live']);
      await _waitCommand(
        (v) =>
            v.isNotEmpty &&
            v[0] == 'onStatus' &&
            v.length >= 4 &&
            v[3] is Map &&
            ((v[3] as Map)['code'] == 'NetStream.Publish.Start' ||
                (v[3] as Map)['code'] == 'NetStream.Publish.Notify'),
        timeout,
        S.tr('服务器未接受推流（推流码可能已过期，请到直播间后台重新获取）'),
      );
      liveSince = DateTime.now();
    } catch (_) {
      await close();
      rethrow;
    }
  }

  /// 发送一条 FLV 视频 tag 的载荷（不含 FLV tag 头）。
  void sendVideo(int timestampMs, Uint8List flvPayload) {
    _sendMessage(_csidVideo, 9, _streamId, timestampMs, flvPayload);
  }

  /// 发送一条 FLV 音频 tag 的载荷。
  void sendAudio(int timestampMs, Uint8List flvPayload) {
    _sendMessage(_csidAudio, 8, _streamId, timestampMs, flvPayload);
  }

  /// 发送 onMetaData（可选，多数服务器不要求）。
  void sendMetadata(Map<String, Object?> meta) {
    final payload = amf0Encode(['@setDataFrame', 'onMetaData', meta]);
    _sendMessage(_csidVideo, 18, _streamId, 0, payload);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      if (_socket != null && _streamId != 0) {
        _sendCommand(_streamId, ['closeStream', 0, null]);
        _sendCommand(0, ['deleteStream', 0, null, _streamId]);
        await _socket!.flush();
      }
    } catch (_) {}
    await _sub?.cancel();
    _sub = null;
    try {
      await _socket?.close();
    } catch (_) {}
    _socket = null;
    _failAll(S.tr('推流已停止'));
  }

  // —— 内部 ——

  Uint8List _u32Bytes(int v) => Uint8List.fromList(_u32(v));

  void _sendMessage(
      int csid, int typeId, int streamId, int ts, Uint8List payload) {
    final socket = _socket;
    if (socket == null || _closed) {
      throw RtmpTargetException(S.tr('推流连接已断开'));
    }
    final bytes = rtmpChunkEncode(
      chunkStreamId: csid,
      messageTypeId: typeId,
      messageStreamId: streamId,
      timestampMs: ts,
      payload: payload,
      chunkSize: chunkSize,
    );
    socket.add(bytes);
    bytesSent += payload.length;
  }

  void _sendCommand(int streamId, List<Object?> values) {
    _sendMessage(_csidCommand, 20, streamId, 0, amf0Encode(values));
  }

  Future<void> _handshake() async {
    final socket = _socket!;
    final rnd = Random.secure();
    final c1 = Uint8List(1536);
    final now = DateTime.now().millisecondsSinceEpoch & 0xFFFFFFFF;
    c1.setRange(0, 4, _u32(now));
    for (var i = 8; i < 1536; i++) {
      c1[i] = rnd.nextInt(256);
    }
    socket.add([3, ...c1]);
    await socket.flush();
    final s = await _readExactly(1 + 1536 + 1536);
    // C2 = 回显 S1
    socket.add(Uint8List.sublistView(s, 1, 1 + 1536));
    await socket.flush();
  }

  final List<int> _rawBuffer = [];
  Completer<void>? _rawWaiter;
  bool _handshakeDone = false;

  Future<Uint8List> _readExactly(int n) async {
    while (_rawBuffer.length < n) {
      if (_closed) throw RtmpTargetException(S.tr('推流连接已断开'));
      _rawWaiter = Completer<void>();
      await _rawWaiter!.future;
    }
    final out = Uint8List.fromList(_rawBuffer.sublist(0, n));
    _rawBuffer.removeRange(0, n);
    _handshakeDone = true;
    // 握手后剩余字节是 chunk 流，交给消息解析
    if (_rawBuffer.isNotEmpty) {
      final rest = Uint8List.fromList(_rawBuffer);
      _rawBuffer.clear();
      _feedChunks(rest);
    }
    return out;
  }

  void _onData(Uint8List data) {
    if (!_handshakeDone) {
      _rawBuffer.addAll(data);
      final w = _rawWaiter;
      _rawWaiter = null;
      w?.complete();
      return;
    }
    _feedChunks(data);
  }

  void _feedChunks(Uint8List data) {
    _incoming.add(data);
    while (true) {
      final buf = _incoming.toBytes();
      final parsed = _tryParseChunk(buf);
      if (parsed == null) {
        _incoming.clear();
        _incoming.add(buf);
        return;
      }
      final (consumed, message) = parsed;
      _incoming.clear();
      if (consumed < buf.length) {
        _incoming.add(Uint8List.sublistView(buf, consumed));
      }
      if (message != null) _dispatch(message);
    }
  }

  /// 解析一个 chunk；数据不足返回 null。返回 (消费字节数, 完整消息?)。
  (int, _RtmpMessage?)? _tryParseChunk(Uint8List buf) {
    if (buf.isEmpty) return null;
    final fmt = buf[0] >> 6;
    var csid = buf[0] & 0x3F;
    var pos = 1;
    if (csid == 0) {
      if (buf.length < 2) return null;
      csid = 64 + buf[1];
      pos = 2;
    } else if (csid == 1) {
      if (buf.length < 3) return null;
      csid = 64 + buf[1] + (buf[2] << 8);
      pos = 3;
    }
    final prev = _chunkStates[csid];
    var timestamp = prev?.timestamp ?? 0;
    var length = prev?.length ?? 0;
    var typeId = prev?.typeId ?? 0;
    var streamId = prev?.streamId ?? 0;
    var extended = false;
    if (fmt == 0) {
      if (buf.length < pos + 11) return null;
      timestamp = _u24(buf, pos);
      length = _u24(buf, pos + 3);
      typeId = buf[pos + 6];
      streamId = ByteData.sublistView(buf, pos + 7, pos + 11)
          .getUint32(0, Endian.little);
      pos += 11;
      extended = timestamp == 0xFFFFFF;
    } else if (fmt == 1) {
      if (buf.length < pos + 7) return null;
      final delta = _u24(buf, pos);
      length = _u24(buf, pos + 3);
      typeId = buf[pos + 6];
      pos += 7;
      extended = delta == 0xFFFFFF;
      timestamp = (prev?.timestamp ?? 0) + (extended ? 0 : delta);
    } else if (fmt == 2) {
      if (buf.length < pos + 3) return null;
      final delta = _u24(buf, pos);
      pos += 3;
      extended = delta == 0xFFFFFF;
      timestamp = (prev?.timestamp ?? 0) + (extended ? 0 : delta);
    }
    if (extended) {
      if (buf.length < pos + 4) return null;
      final ext = ByteData.sublistView(buf, pos, pos + 4).getUint32(0);
      if (fmt == 0) {
        timestamp = ext;
      } else {
        timestamp = (prev?.timestamp ?? 0) + ext;
      }
      pos += 4;
    }
    final state = _chunkStates.putIfAbsent(csid, _ChunkState.new);
    final continuing = state.buffer.isNotEmpty;
    if (!continuing) {
      state
        ..typeId = typeId
        ..streamId = streamId
        ..timestamp = timestamp
        ..length = length;
    }
    final remaining = state.length - state.buffer.length;
    final take = min(_peerChunkSize, remaining);
    if (buf.length < pos + take) return null;
    state.buffer.add(Uint8List.sublistView(buf, pos, pos + take));
    pos += take;
    if (state.buffer.length >= state.length) {
      final payload = state.buffer.toBytes();
      final msg = _RtmpMessage(state.typeId, state.streamId,
          state.timestamp, payload);
      state.buffer.clear();
      state.length = 0;
      return (pos, msg);
    }
    return (pos, null);
  }

  int _u24(Uint8List b, int pos) =>
      (b[pos] << 16) | (b[pos + 1] << 8) | b[pos + 2];

  void _dispatch(_RtmpMessage msg) {
    switch (msg.typeId) {
      case 1: // Set Chunk Size
        if (msg.payload.length >= 4) {
          _peerChunkSize =
              ByteData.sublistView(msg.payload).getUint32(0) & 0x7FFFFFFF;
        }
        return;
      case 4: // User Control：ping → pong
        if (msg.payload.length >= 6) {
          final event =
              ByteData.sublistView(msg.payload).getUint16(0);
          if (event == 6) {
            final pong = Uint8List(6);
            ByteData.sublistView(pong).setUint16(0, 7);
            pong.setRange(2, 6, msg.payload.sublist(2, 6));
            try {
              _sendMessage(_csidControl, 4, 0, 0, pong);
            } catch (_) {}
          }
        }
        return;
      case 20: // AMF0 command
      case 17: // AMF3 command（首字节为 0 时后接 AMF0）
        _pending.add(msg);
        final waiters = List.of(_waiters);
        _waiters.clear();
        for (final w in waiters) {
          if (!w.isCompleted) w.complete(msg);
        }
        return;
      default:
        return;
    }
  }

  Future<List<Object?>> _waitCommand(
    bool Function(List<Object?> values) match,
    Duration timeout,
    String failMessage, {
    int? errorTxn,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      for (var i = 0; i < _pending.length; i++) {
        var payload = _pending[i].payload;
        if (_pending[i].typeId == 17 && payload.isNotEmpty) {
          payload = Uint8List.sublistView(payload, 1);
        }
        final values = amf0Decode(payload);
        // 只认本步事务的 _error；releaseStream/FCPublish 的 _error
        // （不认这两条命令的服务器）不能毒化后续步骤。
        if (values.length >= 2 &&
            values[0] == '_error' &&
            errorTxn != null &&
            values[1] == errorTxn) {
          _pending.removeAt(i);
          throw RtmpTargetException(failMessage);
        }
        // publish 阶段的 onStatus 错误（如推流码无效）同样如实失败。
        if (values.length >= 4 &&
            values[0] == 'onStatus' &&
            values[3] is Map &&
            (values[3] as Map)['level'] == 'error') {
          _pending.removeAt(i);
          throw RtmpTargetException(failMessage);
        }
        if (match(values)) {
          _pending.removeAt(i);
          return values;
        }
      }
      final remain = deadline.difference(DateTime.now());
      if (remain <= Duration.zero) {
        throw RtmpTargetException(failMessage);
      }
      final waiter = Completer<_RtmpMessage>();
      _waiters.add(waiter);
      try {
        await waiter.future.timeout(remain);
      } on TimeoutException {
        throw RtmpTargetException(failMessage);
      }
    }
  }

  void _failAll(String message) {
    final waiters = List.of(_waiters);
    _waiters.clear();
    for (final w in waiters) {
      if (!w.isCompleted) {
        w.completeError(RtmpTargetException(message));
      }
    }
    final rw = _rawWaiter;
    _rawWaiter = null;
    if (rw != null && !rw.isCompleted) {
      rw.completeError(RtmpTargetException(message));
    }
  }
}

class _ChunkState {
  int typeId = 0;
  int streamId = 0;
  int timestamp = 0;
  int length = 0;
  final BytesBuilder buffer = BytesBuilder();
}
