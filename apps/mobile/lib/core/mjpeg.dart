import 'dart:typed_data';

import 'package:screenbridge_protocol/screenbridge_protocol.dart';

/// MJPEG（multipart/x-mixed-replace）流解析器。
///
/// 协议见 docs/protocol.md 第 5 节。每个 part：
///   --sbframe\r\n
///   Content-Type: image/png\r\n
///   X-SB-Ts: 1699999999999\r\n
///   \r\n
///   <二进制>\r\n
class MjpegFrame {
  MjpegFrame({
    required this.bytes,
    required this.headers,
    required this.receivedAtMs,
  });

  final Uint8List bytes;
  final Map<String, String> headers;
  final int receivedAtMs;

  int get timestampMs => int.tryParse(headers['x-sb-ts'] ?? '') ?? 0;
  int get seq => int.tryParse(headers['x-sb-seq'] ?? '') ?? 0;

  /// 端到端延迟：收到时刻 - Host 采集时刻。
  int get latencyMs => timestampMs == 0 ? -1 : receivedAtMs - timestampMs;
}

const List<int> _crlf = [13, 10];
const List<int> _crlfcrlf = [13, 10, 13, 10];

Stream<MjpegFrame> parseMjpegStream(
  Stream<List<int>> input, {
  String boundary = kMjpegBoundary,
  int maxBufferBytes = 16 * 1024 * 1024,
}) async* {
  final delimiter = '--$boundary'.codeUnits;
  var buf = <int>[];

  await for (final chunk in input) {
    buf.addAll(chunk);

    while (true) {
      final start = _indexOf(buf, delimiter, 0);
      if (start < 0) {
        // 还没看到分隔符：缓冲异常增长说明数据不是本协议，丢弃以免 OOM
        if (buf.length > maxBufferBytes) {
          buf = buf.sublist(buf.length - 4096);
        }
        break;
      }

      final headerEnd = _indexOf(buf, _crlfcrlf, start + delimiter.length);
      if (headerEnd < 0) break; // header 还没收全

      final next = _indexOf(buf, delimiter, headerEnd + _crlfcrlf.length);
      if (next < 0) break; // body 还没收全

      final headerText = String.fromCharCodes(
        buf.sublist(start + delimiter.length, headerEnd),
      );
      final headers = <String, String>{};
      for (final line in headerText.split('\r\n')) {
        final idx = line.indexOf(':');
        if (idx <= 0) continue;
        headers[line.substring(0, idx).trim().toLowerCase()] =
            line.substring(idx + 1).trim();
      }

      var bodyStart = headerEnd + _crlfcrlf.length;
      var bodyEnd = next;
      // 去掉 body 尾部紧邻 boundary 的 CRLF
      if (bodyEnd >= 2 &&
          buf[bodyEnd - 2] == _crlf[0] &&
          buf[bodyEnd - 1] == _crlf[1]) {
        bodyEnd -= 2;
      }

      if (bodyEnd > bodyStart) {
        yield MjpegFrame(
          bytes: Uint8List.fromList(buf.sublist(bodyStart, bodyEnd)),
          headers: headers,
          receivedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
      }

      buf = buf.sublist(next);
    }
  }
}

int _indexOf(List<int> haystack, List<int> needle, int from) {
  if (needle.isEmpty) return -1;
  final limit = haystack.length - needle.length;
  outer:
  for (var i = from; i <= limit; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return i;
  }
  return -1;
}
