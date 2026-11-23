import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:screenbridge_protocol/screenbridge_protocol.dart';

import 'mjpeg.dart';

/// 一帧静止画面。
class FrameResult {
  FrameResult({
    required this.bytes,
    required this.width,
    required this.height,
    required this.timestampMs,
    required this.seq,
    required this.receivedAtMs,
    required this.contentType,
  });

  final Uint8List bytes;
  final int width;
  final int height;
  final int timestampMs;
  final int seq;
  final int receivedAtMs;
  final String contentType;

  int get latencyMs => timestampMs == 0 ? -1 : receivedAtMs - timestampMs;
}

/// 与一台 Host 通信的客户端。
class SbClient {
  SbClient({required this.base, this.token});

  final Uri base;
  String? token;

  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6);

  void dispose() {
    _http.close(force: true);
  }

  Uri _u(String path, [Map<String, String>? query]) =>
      base.replace(path: path, queryParameters: query);

  Map<String, String> get _authHeaders => {
        if (token != null) 'Authorization': 'Bearer $token',
      };

  // -------------------------------------------------------------------------
  // 元信息
  // -------------------------------------------------------------------------

  Future<HostInfo> fetchInfo() async {
    final req = await _http.getUrl(_u(SbPaths.info));
    _authHeaders.forEach(req.headers.set);
    final res = await req.close();
    final body = await _readAll(res);
    if (res.statusCode != 200) {
      throw _toException(res.statusCode, body);
    }
    return HostInfo.fromJson(jsonDecode(utf8.decode(body)) as Map<String, dynamic>);
  }

  // -------------------------------------------------------------------------
  // 配对
  // -------------------------------------------------------------------------

  Future<PairResult> pair(String pin, {String clientName = 'ScreenBridge'}) async {
    final req = await _http.postUrl(_u(SbPaths.pair));
    req.headers.contentType = ContentType.json;
    req.add(utf8.encode(jsonEncode({
      'pin': pin,
      'client': {'name': clientName, 'pub': ''},
    })));

    final res = await req.close();
    final body = await _readAll(res);
    if (res.statusCode != 200) {
      throw _toException(res.statusCode, body);
    }
    final result = PairResult.fromJson(
      jsonDecode(utf8.decode(body)) as Map<String, dynamic>,
    );
    token = result.token;
    return result;
  }

  // -------------------------------------------------------------------------
  // 单帧
  // -------------------------------------------------------------------------

  Future<FrameResult> fetchFrame({
    int monitor = 0,
    double scale = 1.0,
    String format = 'png',
    int quality = 85,
  }) async {
    final req = await _http.getUrl(_u(SbPaths.frame, {
      'monitor': '$monitor',
      'format': format,
      'quality': '$quality',
      'scale': scale.toStringAsFixed(2),
    }));
    _authHeaders.forEach(req.headers.set);

    final res = await req.close();
    final body = await _readAll(res);
    if (res.statusCode != 200) {
      throw _toException(res.statusCode, body);
    }

    return FrameResult(
      bytes: Uint8List.fromList(body),
      width: int.tryParse(res.headers.value('x-sb-width') ?? '') ?? 0,
      height: int.tryParse(res.headers.value('x-sb-height') ?? '') ?? 0,
      timestampMs: int.tryParse(res.headers.value('x-sb-ts') ?? '') ?? 0,
      seq: int.tryParse(res.headers.value('x-sb-seq') ?? '') ?? 0,
      receivedAtMs: DateTime.now().millisecondsSinceEpoch,
      contentType: res.headers.contentType?.mimeType ?? 'image/png',
    );
  }

  // -------------------------------------------------------------------------
  // 实时流
  // -------------------------------------------------------------------------

  Future<Stream<MjpegFrame>> openStream({
    int monitor = 0,
    int fps = 30,
    double scale = 1.0,
    int quality = 80,
  }) async {
    final req = await _http.getUrl(_u(SbPaths.stream, {
      'monitor': '$monitor',
      'fps': '$fps',
      'scale': scale.toStringAsFixed(2),
      'quality': '$quality',
    }));
    _authHeaders.forEach(req.headers.set);

    final res = await req.close();
    if (res.statusCode != 200) {
      final body = await _readAll(res);
      throw _toException(res.statusCode, body);
    }
    return parseMjpegStream(res);
  }

  // -------------------------------------------------------------------------
  // 内部
  // -------------------------------------------------------------------------

  Future<List<int>> _readAll(HttpClientResponse res) async {
    final out = <int>[];
    await for (final chunk in res) {
      out.addAll(chunk);
    }
    return out;
  }

  SbException _toException(int status, List<int> body) {
    SbError error;
    try {
      error = SbError.fromJson(jsonDecode(utf8.decode(body)));
    } catch (_) {
      error = SbError(
        status == 401 ? SbErrorCode.tokenInvalid : SbErrorCode.unknown,
        'HTTP $status',
      );
    }
    return SbException(error, statusCode: status);
  }
}
