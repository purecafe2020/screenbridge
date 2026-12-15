import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/range_proxy.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';

void main() {
  group('upstreamSkipBytes 200 形态区分', () {
    test('206 不跳', () {
      expect(
          upstreamSkipBytes(
              statusCode: 206,
              contentLength: 100,
              total: 1000,
              cursor: 500,
              chunkEnd: 599),
          0);
    });
    test('整文件 200 跳 cursor', () {
      expect(
          upstreamSkipBytes(
              statusCode: 200,
              contentLength: 1000,
              total: 1000,
              cursor: 500,
              chunkEnd: 599),
          500);
    });
    test('range 参数形态部分 200 不跳（截断音轨回归）', () {
      expect(
          upstreamSkipBytes(
              statusCode: 200,
              contentLength: 100,
              total: 1000,
              cursor: 500,
              chunkEnd: 599),
          0);
      // 总长未知时区间长响应同样是部分响应
      expect(
          upstreamSkipBytes(
              statusCode: 200,
              contentLength: 100,
              total: null,
              cursor: 500,
              chunkEnd: 599),
          0);
    });
  });

  group('音频解码错误恢复判定', () {
    bool decide({
      String error = 'Error decoding audio.',
      bool ext = true,
      bool vod = false,
      Duration pos = const Duration(seconds: 80),
      int rec = 0,
      Duration last = Duration.zero,
      bool flight = false,
    }) =>
        shouldRecoverAudioDecode(
          error: error,
          hasExternalAudio: ext,
          isVod: vod,
          position: pos,
          recoveries: rec,
          lastRecoveryPosition: last,
          inFlight: flight,
        );
    test('已播合流解码错误恢复', () {
      expect(isAudioDecodeError('Error decoding audio.'), isTrue);
      expect(decide(), isTrue);
    });
    test('合一流点播同样恢复（抖音/360 真机约66秒解码错误）', () {
      expect(decide(ext: false, vod: true), isTrue);
      expect(decide(ext: false, vod: true, rec: 3), isFalse);
    });
    test('无外挂音轨且非点播/刚起播/非解码错误不恢复', () {
      expect(decide(ext: false), isFalse);
      expect(decide(pos: const Duration(seconds: 2)), isFalse);
      expect(decide(error: 'HTTP error 403'), isFalse);
    });
    test('次数封顶与推进间隔防死循环', () {
      expect(decide(rec: 3), isFalse);
      expect(
          decide(
              rec: 1,
              pos: const Duration(seconds: 90),
              last: const Duration(seconds: 80)),
          isFalse);
      expect(
          decide(
              rec: 1,
              pos: const Duration(seconds: 110),
              last: const Duration(seconds: 80)),
          isTrue);
      expect(decide(flight: true), isFalse);
    });
  });

  group('BoundedRangeProxy 集成（本地上游模拟 googlevideo）', () {
    late HttpServer upstream;
    late List<int> data;
    // 上游行为开关
    var paramPartial200 = false;
    var failFirstChunkOnce = false;
    var truncateChunkOnce = false;
    var emptyChunkOnce = false;
    var misalignChunkOnce = false;

    setUp(() async {
      data = List.generate(10000, (i) => i % 251);
      paramPartial200 = false;
      failFirstChunkOnce = false;
      truncateChunkOnce = false;
      emptyChunkOnce = false;
      misalignChunkOnce = false;
      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        final rangeParam = req.uri.queryParameters['range'];
        if (failFirstChunkOnce && rangeParam == null) {
          failFirstChunkOnce = false;
          req.response.statusCode = 403;
          await req.response.close();
          return;
        }
        int? start;
        int? end;
        if (rangeParam != null) {
          final p = rangeParam.split('-');
          start = int.parse(p[0]);
          end = int.parse(p[1]);
          if (paramPartial200) {
            // &range= 形态被接受：200 + 区间体（无 Content-Range）
            final body = data.sublist(start, end + 1);
            req.response.statusCode = 200;
            req.response.headers.contentType = ContentType('audio', 'mp4');
            req.response.headers.contentLength = body.length;
            req.response.add(body);
            await req.response.close();
            return;
          }
        } else {
          final r = parseRangeRequest(req.headers.value('range'));
          if (r is SpanRange) {
            start = r.start;
            end = r.end;
          }
        }
        if (start == null) {
          req.response.headers.contentLength = data.length;
          req.response.add(data);
          await req.response.close();
          return;
        }
        final e = (end == null || end >= data.length) ? data.length - 1 : end;
        if (start >= data.length) {
          req.response.statusCode = 416;
          req.response.headers
              .set('Content-Range', 'bytes */${data.length}');
          await req.response.close();
          return;
        }
        if (emptyChunkOnce && start > 0) {
          emptyChunkOnce = false;
          // 206 却回空体干净 EOF：旧逻辑直接截断响应
          req.response.statusCode = 206;
          req.response.headers
              .set('Content-Range', 'bytes $start-$e/${data.length}');
          req.response.headers.contentLength = 0;
          await req.response.close();
          return;
        }
        if (misalignChunkOnce && start > 0) {
          misalignChunkOnce = false;
          // 206 却从 0 起：错位字节拼进音轨必解码错误
          final body0 = data.sublist(0, e - start + 1);
          req.response.statusCode = 206;
          req.response.headers.set(
              'Content-Range', 'bytes 0-${body0.length - 1}/${data.length}');
          req.response.headers.contentLength = body0.length;
          req.response.add(body0);
          await req.response.close();
          return;
        }
        var body = data.sublist(start, e + 1);
        req.response.statusCode = 206;
        req.response.headers.contentType = ContentType('audio', 'mp4');
        req.response.headers
            .set('Content-Range', 'bytes $start-$e/${data.length}');
        if (truncateChunkOnce && start > 0) {
          truncateChunkOnce = false;
          // 声明整块长度却中途断流（截断形态）：原始
          // socket 写一半就销毁。
          final socket =
              await req.response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 206 Partial Content\r\n'
              'Content-Type: audio/mp4\r\n'
              'Content-Range: bytes $start-$e/${data.length}\r\n'
              'Content-Length: ${body.length}\r\n\r\n');
          socket.add(body.sublist(0, body.length ~/ 2));
          await socket.flush();
          socket.destroy();
          return;
        }
        req.response.headers.contentLength = body.length;
        req.response.add(body);
        await req.response.close();
      });
    });

    tearDown(() async => upstream.close(force: true));

    Future<List<int>> fetchViaProxy({String? range}) async {
      final proxy = BoundedRangeProxy(
          chunkBytes: 1000, firstChunkBytes: 1000);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/audio', const {});
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(url));
        if (range != null) req.headers.set('Range', range);
        final res = await req.close();
        expect(res.statusCode, anyOf(200, 206));
        return await res.expand((c) => c).toList();
      } finally {
        client.close(force: true);
      }
    }

    test('开放式请求逐块拼回完整文件', () async {
      expect(await fetchViaProxy(range: 'bytes=0-'), data);
    });

    test('seek 到中段拼回尾部', () async {
      expect(await fetchViaProxy(range: 'bytes=5500-'), data.sublist(5500));
    });

    test('403 换 range 参数部分 200 不截断（真机回归）', () async {
      failFirstChunkOnce = true;
      paramPartial200 = true;
      expect(await fetchViaProxy(range: 'bytes=5500-'), data.sublist(5500));
    });

    test('上游中途断流续拉补齐', () async {
      truncateChunkOnce = true;
      expect(await fetchViaProxy(range: 'bytes=0-'), data);
    });

    test('上游空块 EOF 同位置重拉不截断', () async {
      emptyChunkOnce = true;
      expect(await fetchViaProxy(range: 'bytes=0-'), data);
    });

    test('上游 206 错位区间丢弃重拉不拼错位字节', () async {
      misalignChunkOnce = true;
      expect(await fetchViaProxy(range: 'bytes=0-'), data);
    });
  });
}
