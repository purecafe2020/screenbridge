import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_protocol/screenbridge_protocol.dart';
import 'package:screenbridge_mobile/core/mjpeg.dart';

void main() {
  group('协议模型与 protocol.json 对齐', () {
    test('DeviceAnnounce 解析 Host 的 announce', () {
      final json = {
        'sb': 1,
        'v': 1,
        'id': 'abc123',
        'name': '客厅电视',
        'host': '192.168.1.23',
        'port': 8710,
        'caps': ['shot', 'mjpeg'],
        'pairRequired': true,
        'tls': false,
      };

      final d = DeviceAnnounce.fromJson(json);
      expect(d.id, 'abc123');
      expect(d.name, '客厅电视');
      expect(d.port, 8710);
      expect(d.supportsMjpeg, isTrue);
      expect(d.isCompatible, isTrue);
      expect(d.baseUri.toString(), 'http://192.168.1.23:8710');
    });

    test('probe 包固定为 {sb:1, q:discover}', () {
      expect(DeviceAnnounce.probe, {'sb': 1, 'q': 'discover'});
    });

    test('协议版本不匹配时 isCompatible=false', () {
      final d = DeviceAnnounce.fromJson({
        'sb': 1,
        'v': 99,
        'id': 'x',
        'name': 'y',
        'host': '1.2.3.4',
        'port': 8710,
      });
      expect(d.isCompatible, isFalse);
    });

    test('HostInfo 解析 monitors', () {
      final info = HostInfo.fromJson({
        'id': 'abc',
        'name': 'TV',
        'protocol': 1,
        'appVersion': '0.1.0',
        'caps': ['shot', 'mjpeg'],
        'pairRequired': true,
        'tls': false,
        'monitors': [
          {'id': 0, 'label': '主屏', 'width': 1920, 'height': 1080, 'scale': 1.0},
        ],
      });
      expect(info.monitors.single.resolutionLabel, '1920x1080');
      expect(info.monitorById(null)!.id, 0);
      expect(info.monitorById(7), isNull);
    });

    test('错误体解析出 code，而不是抛异常', () {
      final err = SbError.fromJson({
        'error': {'code': 'PIN_MISMATCH', 'message': 'PIN 不正确'}
      });
      expect(err.code, SbErrorCode.pinMismatch);
      expect(err.message, 'PIN 不正确');
      expect(err.code.actionableByUser, isFalse);

      // 非标准响应也要能兜住
      final bad = SbError.fromJson('<html>502</html>');
      expect(bad.code, SbErrorCode.unknown);
    });

    test('NO_CAPTURE 提示用户需在大屏侧操作', () {
      expect(SbErrorCode.parse('NO_CAPTURE').actionableByUser, isTrue);
    });
  });

  group('MJPEG 解析器', () {
    test('能从一个字节流中切出两帧并解析头部', () async {
      final frame1 = utf8.encode('AAAA');
      final frame2 = utf8.encode('BBBBBB');

      List<int> part(List<int> body, int ts) => [
            ...utf8.encode('--sbframe\r\n'),
            ...utf8.encode('Content-Type: image/png\r\n'),
            ...utf8.encode('X-SB-Ts: $ts\r\n'),
            ...utf8.encode('\r\n'),
            ...body,
            ...utf8.encode('\r\n'),
          ];

      final bytes = <int>[
        ...part(frame1, 1000),
        ...part(frame2, 2000),
        ...utf8.encode('--sbframe\r\n'),
      ];

      // 故意按不规则分片喂进去，验证跨 chunk 的边界处理
      final chunks = <List<int>>[
        bytes.sublist(0, 7),
        bytes.sublist(7, 30),
        bytes.sublist(30, bytes.length - 5),
        bytes.sublist(bytes.length - 5),
      ];

      final frames = await parseMjpegStream(Stream.fromIterable(chunks)).toList();

      expect(frames.length, 2);
      expect(frames[0].bytes, frame1);
      expect(frames[0].timestampMs, 1000);
      expect(frames[1].bytes, frame2);
      expect(frames[1].timestampMs, 2000);
    });

    test('延迟 = 收到时刻 - X-SB-Ts', () {
      final f = MjpegFrame(
        bytes: Uint8List(0),
        headers: {'x-sb-ts': '1000'},
        receivedAtMs: 1050,
      );
      expect(f.latencyMs, 50);
    });
  });
}
