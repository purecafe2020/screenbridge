// 缺陷 6（解析总超时 + 响应体上限）与 7（GBK 台名解码）回归测试。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart'
    show StreamSourceException;
import 'package:screenbridge_mobile/core/parse_backend.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';

List<int> hex(String s) => [
      for (var i = 0; i < s.length; i += 2)
        int.parse(s.substring(i, i + 2), radix: 16),
    ];

void main() {
  group('缺陷7 GBK 解码', () {
    test('常见台名 GBK 字节解码正确', () {
      expect(decodeGbkBytes(hex('d1ebcad3d2bbccd7')), '央视一套');
      expect(decodeGbkBytes(hex('bafec4cfcec0cad3')), '湖南卫视');
      expect(decodeGbkBytes(hex('b7efbbcbcec0cad3d6d0cec4cca8')), '凤凰卫视中文台');
      expect(decodeGbkBytes(hex('434354562d31d7dbbacf')), 'CCTV-1综合');
      expect(decodeGbkBytes(hex('d5e3bdadcec0cad3b8dfc7e5')), '浙江卫视高清');
    });

    test('ASCII 透传、0x80 为欧元、非法/截断字节为 U+FFFD 且不吞后续', () {
      expect(decodeGbkBytes(utf8.encode('abc-123')), 'abc-123');
      expect(decodeGbkBytes([0x80]), '€');
      expect(decodeGbkBytes([0xFF, 0x61]), '\uFFFD' 'a');
      expect(decodeGbkBytes([0xD1]), '\uFFFD'); // 截断的首字节
      // 首字节后跟非法次字节：只坏一字，后续台名保留
      expect(decodeGbkBytes([0xD1, 0x20, ...hex('cec0cad3')]), '\uFFFD 卫视');
    });

    test('decodePlaylistBytes: UTF-8 不误判、GBK 回退、charset 强制、BOM', () {
      final utf8Body = utf8.encode('#EXTM3U\n央视一套');
      expect(decodePlaylistBytes(utf8Body), '#EXTM3U\n央视一套');
      final gbkBody = [...utf8.encode('#EXTM3U\n'), ...hex('d1ebcad3d2bbccd7')];
      expect(decodePlaylistBytes(gbkBody), '#EXTM3U\n央视一套');
      expect(decodePlaylistBytes(gbkBody, charset: 'gb2312'), '#EXTM3U\n央视一套');
      expect(decodePlaylistBytes([0xEF, 0xBB, 0xBF, ...utf8Body]),
          '#EXTM3U\n央视一套');
      // UTF-16LE BOM
      final u16 = <int>[0xFF, 0xFE];
      for (final u in '央视'.codeUnits) {
        u16.addAll([u & 0xFF, u >> 8]);
      }
      expect(decodePlaylistBytes(u16), '央视');
    });

    test('GBK IPTV 播单经 M3uStreamResolver 台名正确', () async {
      final body = <int>[
        ...utf8.encode('#EXTM3U\n#EXTINF:-1 group-title="'),
        ...hex('d1ebcad3'), // 央视
        ...utf8.encode('",'),
        ...hex('d1ebcad3d2bbccd7'), // 央视一套
        ...utf8.encode('\nhttp://example.com/cctv1.m3u8\n#EXTINF:-1,'),
        ...hex('bafec4cfcec0cad3'), // 湖南卫视
        ...utf8.encode('\nhttp://example.com/hunan.m3u8\n'),
      ];
      final client = MockClient((req) async =>
          http.Response.bytes(body, 200, headers: {
            'content-type': 'application/x-mpegurl', // 无 charset
          }));
      final r = await const M3uStreamResolver()
          .resolve('http://example.com/list.m3u', client: client);
      expect(r.channels.map((c) => c.name), ['央视一套', '湖南卫视']);
      expect(r.channels.first.group, '央视');
    });
  });

  group('缺陷6 总时限 ParseDeadline', () {
    test('串行尝试共享剩余：timeoutFor 取小、到期为零', () {
      var now = DateTime(2026, 1, 1);
      final d = ParseDeadline(const Duration(seconds: 30), now: () => now);
      expect(d.timeoutFor(const Duration(seconds: 25)),
          const Duration(seconds: 25));
      now = now.add(const Duration(seconds: 20));
      // 第二次尝试只剩 10s，不再新拿 25s
      expect(d.timeoutFor(const Duration(seconds: 25)),
          const Duration(seconds: 10));
      now = now.add(const Duration(seconds: 11));
      expect(d.expired, isTrue);
      expect(d.timeoutFor(const Duration(seconds: 25)), Duration.zero);
    });

    test('run 到期抛 TimeoutException，已到期立即抛', () async {
      final d = ParseDeadline(const Duration(milliseconds: 50));
      await expectLater(
        d.run(Future.delayed(const Duration(milliseconds: 300))),
        throwsA(isA<TimeoutException>()),
      );
      final dead = ParseDeadline(Duration.zero);
      await expectLater(dead.run(Future.value(1)),
          throwsA(isA<TimeoutException>()));
    });
  });

  group('缺陷6 响应体上限 readCappedBytes', () {
    test('超限中止并抛 BodyTooLargeException', () async {
      final s = Stream.fromIterable([
        List.filled(600, 1),
        List.filled(600, 2),
      ]);
      await expectLater(readCappedBytes(s, maxBytes: 1000),
          throwsA(isA<BodyTooLargeException>()));
    });

    test('trim 模式只保留上限字节', () async {
      final s = Stream.fromIterable([
        List.filled(600, 1),
        List.filled(600, 2),
      ]);
      final out = await readCappedBytes(s, maxBytes: 1000, trim: true);
      expect(out.length, 1000);
    });

    test('慢速滴流受总时限约束', () async {
      final controller = StreamController<List<int>>();
      controller.add([1, 2, 3]); // 之后永不关闭
      await expectLater(
        readCappedBytes(controller.stream,
            maxBytes: 1000,
            deadline: ParseDeadline(const Duration(milliseconds: 50))),
        throwsA(isA<TimeoutException>()),
      );
      await controller.close();
    });

    test('M3U 播单超限如实报错，不拿截断列表冒充', () async {
      final client = MockClient((req) async => http.Response.bytes(
          List.filled(5000, 0x61), 200));
      await expectLater(
        const M3uStreamResolver().resolve('http://example.com/big.m3u',
            client: client, maxBytes: 1000),
        throwsA(isA<StreamSourceException>()),
      );
    });

    test('M3U 抓取受总时限约束', () async {
      final client = MockClient((req) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return http.Response('#EXTM3U', 200);
      });
      await expectLater(
        const M3uStreamResolver().resolve('http://example.com/slow.m3u',
            client: client,
            deadline: ParseDeadline(const Duration(milliseconds: 50))),
        throwsA(isA<TimeoutException>()),
      );
    });

    test('独立音轨探测超限报探测失败而非音画合一', () async {
      final client = MockClient((req) async => http.Response.bytes(
          utf8.encode('#EXTM3U\n${'x' * 5000}'), 200));
      final r = await probeSeparateAudioSelection('https://e/master.m3u8',
          client: client, maxBytes: 1000);
      expect(r.stage, SeparateAudioProbeStage.networkError);
      expect(r.probeFailed, isTrue);
    });
  });

  group('缺陷6 解析服务串行跳共享总时限', () {
    setUp(() async => ParseBackend.save('http://127.0.0.1:9'));
    tearDown(() async => ParseBackend.save(''));

    test('重定向每跳延迟叠加不超过总时限', () async {
      var hops = 0;
      final client = MockClient((req) async {
        hops++;
        await Future<void>.delayed(const Duration(milliseconds: 80));
        return http.Response('', 302, headers: {'location': '/next$hops'});
      });
      final sw = Stopwatch()..start();
      await expectLater(
        const RemoteParserResolver().resolve(
          'https://www.douyin.com/video/1',
          client: client,
          deadline: ParseDeadline(const Duration(milliseconds: 150)),
        ),
        throwsA(isA<StreamSourceException>()),
      );
      // 旧实现每跳 25s、四跳可达 100s；总限 150ms 应在 ~150ms 放弃
      expect(sw.elapsedMilliseconds, lessThan(400));
      expect(hops, lessThan(4));
    });

    test('解析服务响应体超限如实报错', () async {
      final client = MockClient((req) async =>
          http.Response('{"url":"http://e/a.m3u8","pad":"${'x' * 5000}"}', 200));
      await expectLater(
        const RemoteParserResolver().resolve('https://www.douyin.com/video/1',
            client: client, maxBytes: 1000),
        throwsA(isA<StreamSourceException>()),
      );
    });

    test('正常 JSON 响应不受影响', () async {
      final client = MockClient((req) async =>
          http.Response('{"code":200,"data":{"url":"http://e/a.m3u8"}}', 200));
      final r = await const RemoteParserResolver()
          .resolve('https://www.douyin.com/video/1', client: client);
      expect(r.channels.single.url, 'http://e/a.m3u8');
    });

    test('总时限已耗尽时回退链不再打后端', () async {
      const primary = StreamSourceException('primary failed');
      await expectLater(
        resolveViaBackendOrThrow('https://www.douyin.com/video/1', primary,
            deadline: ParseDeadline(Duration.zero)),
        throwsA(same(primary)),
      );
    });
  });
}
