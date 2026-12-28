import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/range_proxy.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

void main() {
  group('bounded range proxy helpers', () {
    test('googlevideo hosts only', () {
      expect(needsBoundedRangeProxy('https://rr1---sn-x.googlevideo.com/v'),
          isTrue);
      expect(needsBoundedRangeProxy('https://www.youtube.com/watch'), isFalse);
      expect(needsBoundedRangeProxy('https://example.com/a.mp4'), isFalse);
    });
    test('HLS manifest/segments never range-proxied (live)', () {
      expect(
          needsBoundedRangeProxy(
              'https://manifest.googlevideo.com/api/manifest/hls_variant/x/playlist/index.m3u8'),
          isFalse);
      expect(
          needsBoundedRangeProxy(
              'https://rr1---sn-x.googlevideo.com/api/manifest/hls/x'),
          isFalse);
      expect(
          needsBoundedRangeProxy(
              'https://rr1---sn-x.googlevideo.com/videoplayback?x=1'),
          isTrue);
    });
    test('parseRangeHeader', () {
      expect(parseRangeHeader('bytes=0-'), (0, null));
      expect(parseRangeHeader('bytes=100-199'), (100, 199));
      expect(parseRangeHeader(null), isNull);
      expect(parseRangeHeader('garbage'), isNull);
    });
    test('boundedChunkPlan caps chunk size', () {
      expect(boundedChunkPlan(0, null, chunk: 10), [(0, 9)]);
      expect(boundedChunkPlan(0, 25, chunk: 10), [(0, 9), (10, 19), (20, 25)]);
      expect(boundedChunkPlan(10, 5), isEmpty);
    });
  });
  group('visitorData', () {
    test('extracts from homepage html', () {
      expect(extractVisitorData('{"visitorData":"Cgtabc123"}'), 'Cgtabc123');
      expect(extractVisitorData('<html>none</html>'), isNull);
    });
    test('extra clients present, android rank below tv/mweb', () {
      final names = youtubeClientProfiles.map((c) => c.clientName).toList();
      expect(names, containsAll(['VISIONOS', 'TVHTML5', 'MWEB', 'ANDROID']));
      expect(youtubeClientDownloadRank('TVHTML5'),
          lessThan(youtubeClientDownloadRank('ANDROID')));
    });
  });
  group('BoundedRangeProxy 诊断计数与缺陷修复（本地上游）', () {
    late HttpServer upstream;
    late List<int> data;
    // 上游行为开关
    var fail403Once = false;
    var status416Once = false;
    var noContentRange = false;
    int? emptyOnceAt;
    int? misalignOnceAt;
    int? overlongOnceAt;
    int? truncateOnceAt;
    var upstreamDelay = Duration.zero;
    var upstreamRequests = 0;

    setUp(() async {
      data = List.generate(10000, (i) => i % 251);
      fail403Once = false;
      status416Once = false;
      noContentRange = false;
      emptyOnceAt = null;
      misalignOnceAt = null;
      overlongOnceAt = null;
      truncateOnceAt = null;
      upstreamDelay = Duration.zero;
      upstreamRequests = 0;
      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        upstreamRequests++;
        if (upstreamDelay > Duration.zero) {
          await Future<void>.delayed(upstreamDelay);
        }
        final rangeParam = req.uri.queryParameters['range'];
        final isParam = rangeParam != null;
        if (fail403Once && !isParam) {
          fail403Once = false;
          req.response.statusCode = 403;
          await req.response.close();
          return;
        }
        if (status416Once && !isParam) {
          // Range 头形态被拒报 416，&range= 参数形态可用
          status416Once = false;
          req.response.statusCode = 416;
          req.response.headers.set('Content-Range', 'bytes */${data.length}');
          await req.response.close();
          return;
        }
        int? start;
        int? end;
        if (isParam) {
          final p = rangeParam.split('-');
          start = int.parse(p[0]);
          end = int.parse(p[1]);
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
        if (start >= data.length) {
          req.response.statusCode = 416;
          req.response.headers.set('Content-Range', 'bytes */${data.length}');
          await req.response.close();
          return;
        }
        final e = (end == null || end >= data.length) ? data.length - 1 : end;
        if (emptyOnceAt == start) {
          emptyOnceAt = null;
          req.response.statusCode = 206;
          req.response.headers
              .set('Content-Range', 'bytes $start-$e/${data.length}');
          req.response.headers.contentLength = 0;
          await req.response.close();
          return;
        }
        if (misalignOnceAt == start) {
          misalignOnceAt = null;
          final body0 = data.sublist(0, e - start + 1);
          req.response.statusCode = 206;
          req.response.headers.set(
              'Content-Range', 'bytes 0-${body0.length - 1}/${data.length}');
          req.response.headers.contentLength = body0.length;
          req.response.add(body0);
          await req.response.close();
          return;
        }
        if (overlongOnceAt == start) {
          overlongOnceAt = null;
          // 206 无 Content-Range 却回整文件长：起始偏移
          // 无法证明（实际从 0 起），必须丢弃重拉
          req.response.statusCode = 206;
          req.response.headers.contentLength = data.length;
          req.response.add(data);
          await req.response.close();
          return;
        }
        final body = data.sublist(start, e + 1);
        if (truncateOnceAt == start) {
          truncateOnceAt = null;
          final socket = await req.response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 206 Partial Content\r\n'
              'Content-Range: bytes $start-$e/${data.length}\r\n'
              'Content-Length: ${body.length}\r\n\r\n');
          socket.add(body.sublist(0, body.length ~/ 2));
          await socket.flush();
          socket.destroy();
          return;
        }
        req.response.statusCode = 206;
        if (!noContentRange) {
          req.response.headers
              .set('Content-Range', 'bytes $start-$e/${data.length}');
        }
        req.response.headers.contentLength = body.length;
        req.response.add(body);
        await req.response.close();
      });
    });

    tearDown(() async => upstream.close(force: true));

    Future<(BoundedRangeProxy, List<int>)> fetchViaProxy(
        {String? range}) async {
      final proxy = BoundedRangeProxy(chunkBytes: 1000, firstChunkBytes: 1000);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/audio?sig=secret', const {});
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(url));
        if (range != null) req.headers.set('Range', range);
        final res = await req.close();
        expect(res.statusCode, anyOf(200, 206));
        return (proxy, await res.expand((c) => c).toList());
      } finally {
        client.close(force: true);
      }
    }

    // 精确 snapshot 断言须等代理收尾：声明 Content-Length
    // 时客户端收到末字节即返回，代理的 cursor/lastError
    // 等计数可能还在 await 后更新（Windows 调度下竞态，
    // CI #53/#55 四条精确断言挂）。轮询至期望值或超时，
    // 超时后仍以精确相等断言，失败信息不打折。
    Future<void> expectSnapshot(
        BoundedRangeProxy proxy, List<String> expected) async {
      var actual = proxy.diagnosticsSnapshot();
      for (var i = 0; i < 100; i++) {
        if (actual.length == expected.length &&
            List.generate(actual.length, (j) => actual[j] == expected[j])
                .every((e) => e)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
        actual = proxy.diagnosticsSnapshot();
      }
      expect(actual, expected);
    }

    test('snapshot 计数正确：状态码分布/空块/错位/重试', () async {
      fail403Once = true;
      misalignOnceAt = 1000;
      emptyOnceAt = 2000;
      final (proxy, bytes) = await fetchViaProxy(range: 'bytes=0-');
      expect(bytes, data);
      // 403 重试参数形态 + 错位丢弃重拉 + 空块重拉，
      // 其余 7 块直达：req=13，206 共 12 次
      await expectSnapshot(proxy, [
        'range-proxy#1 role=video host=127.0.0.1 req=13 status={206:12,403:1} '
            'retry=1 cont=0 empty=1 misalign=1 cursor=10000 '
            'sent=10000 paced=0 pacedMs=0 lastErr=none'
      ]);
    });

    test('snapshot 无上游请求时为空', () async {
      final proxy = BoundedRangeProxy();
      await proxy.register(
          'http://127.0.0.1:${upstream.port}/audio?sig=secret', const {});
      expect(proxy.diagnosticsSnapshot(), isEmpty);
    });

    test('上游截断续拉计数 cont', () async {
      truncateOnceAt = 1000;
      final (proxy, bytes) = await fetchViaProxy(range: 'bytes=0-');
      expect(bytes, data);
      await expectSnapshot(proxy, [
        'range-proxy#1 role=video host=127.0.0.1 req=11 status={206:11} '
            'retry=0 cont=1 empty=0 misalign=0 cursor=10000 '
            'sent=10000 paced=0 pacedMs=0 lastErr=none'
      ]);
    });

    test('416 换 range 参数形态重试成功', () async {
      status416Once = true;
      final (proxy, bytes) = await fetchViaProxy(range: 'bytes=5500-');
      expect(bytes, data.sublist(5500));
      await expectSnapshot(proxy, [
        'range-proxy#1 role=video host=127.0.0.1 req=6 status={206:5,416:1} '
            'retry=1 cont=0 empty=0 misalign=0 cursor=10000 '
            'sent=4500 paced=0 pacedMs=0 lastErr=none'
      ]);
    });

    test('206 无 Content-Range 超长丢弃重拉成功', () async {
      overlongOnceAt = 1000;
      final (proxy, bytes) = await fetchViaProxy(range: 'bytes=0-');
      expect(bytes, data);
      await expectSnapshot(proxy, [
        'range-proxy#1 role=video host=127.0.0.1 req=11 status={206:11} '
            'retry=0 cont=0 empty=0 misalign=1 cursor=10000 '
            'sent=10000 paced=0 pacedMs=0 lastErr=none'
      ]);
    });

    test('总长未知 chunked 转发，真 EOF 416 换形态后正常收尾', () async {
      noContentRange = true;
      final (proxy, bytes) = await fetchViaProxy(range: 'bytes=0-');
      expect(bytes, data);
      // 10 块数据 + EOF 处头形态/参数形态各一次 416
      await expectSnapshot(proxy, [
        'range-proxy#1 role=video host=127.0.0.1 req=12 status={206:10,416:2} '
            'retry=1 cont=0 empty=0 misalign=0 cursor=10000 '
            'sent=10000 paced=0 pacedMs=0 lastErr=none'
      ]);
    });

    test('后缀 Range 探针加一块', () async {
      final (proxy, bytes) = await fetchViaProxy(range: 'bytes=-500');
      expect(bytes, data.sublist(9500));
      expect(proxy.diagnosticsSnapshot().single, contains('req=2'));
      expect(proxy.diagnosticsSnapshot().single, contains('sent=500'));
    });

    test('audio 角色失败诊断带 role/host/status，不含签名', () async {
      // 上游对一切请求 403：audio-only 轨失败必须能从
      // snapshot 分清是声音轨、哪个 host、什么状态码。
      final proxy = BoundedRangeProxy(chunkBytes: 1000, firstChunkBytes: 1000);
      final dead = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      dead.listen((req) async {
        req.response.statusCode = 403;
        await req.response.close();
      });
      try {
        final url = await proxy.register(
            'http://127.0.0.1:${dead.port}/audio?sig=secret', const {},
            role: 'audio');
        final client = HttpClient();
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set('Range', 'bytes=0-');
        final res = await req.close();
        await res.drain<void>();
        client.close(force: true);
        final line = proxy.diagnosticsSnapshot().single;
        expect(line, contains('role=audio'));
        expect(line, contains('host=127.0.0.1'));
        expect(line, contains('403:2')); // 首块同形态重试一次
        expect(line, contains('lastErr=status-403'));
        expect(line, isNot(contains('secret')));
      } finally {
        await dead.close(force: true);
      }
    });

    test('客户端断开立即收尾，不再逐块拉上游', () async {
      upstreamDelay = const Duration(milliseconds: 80);
      final proxy = BoundedRangeProxy(chunkBytes: 1000, firstChunkBytes: 1000);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/audio?sig=secret', const {});
      final client = HttpClient();
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('Range', 'bytes=0-');
      final res = await req.close();
      final firstData = Completer<void>();
      final sub = res.listen((_) {
        if (!firstData.isCompleted) firstData.complete();
      }, onError: (_) {});
      await firstData.future;
      await sub.cancel();
      client.close(force: true);
      // 轮询 snapshot 等断开被记录
      var line = '';
      for (var i = 0; i < 50; i++) {
        final snap = proxy.diagnosticsSnapshot();
        if (snap.isNotEmpty) line = snap.single;
        if (line.contains('lastErr=client-disconnect')) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(line, contains('lastErr=client-disconnect'));
      expect(upstreamRequests, lessThan(10));
      final settled = upstreamRequests;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(upstreamRequests, settled);
    });

    test('限速：突发后暂停上游拉取，数据完整且诊断计数', () async {
      // 注入小突发/小速率：10000 字节、突发 2000、
      // 速率 20000B/s，分块 1000。突发覆盖首块+一块，
      // 其余 8 块每块约等 50ms，总耗时明显 > 全速。
      final proxy = BoundedRangeProxy(
        chunkBytes: 1000,
        firstChunkBytes: 1000,
        paceRateOverrideBytesPerSec: 20000,
        paceBurstOverrideBytes: 2000,
      );
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/audio?sig=secret', const {});
      final client = HttpClient();
      try {
        final sw = Stopwatch()..start();
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set('Range', 'bytes=0-');
        final res = await req.close();
        final bytes = await res.expand((c) => c).toList();
        sw.stop();
        expect(bytes, data);
        // (10000-2000)/20000 = 400ms 理论下限，留余量
        expect(sw.elapsedMilliseconds, greaterThan(250));
        final line = proxy.diagnosticsSnapshot().single;
        expect(line, contains('sent=10000'));
        final paced =
            int.parse(RegExp(r'paced=(\d+)').firstMatch(line)!.group(1)!);
        expect(paced, greaterThan(0));
        expect(line, contains('lastErr=none'));
      } finally {
        client.close(force: true);
      }
    });

    test('限速等待中客户端断开立即收尾，不傻等不续拉', () async {
      // 突发只够首块，速率极低：第二块要等很久，
      // 客户端断开后应立刻收尾而非等满。
      final proxy = BoundedRangeProxy(
        chunkBytes: 1000,
        firstChunkBytes: 1000,
        paceRateOverrideBytesPerSec: 1000,
        paceBurstOverrideBytes: 1000,
      );
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/audio?sig=secret', const {});
      final client = HttpClient();
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('Range', 'bytes=0-');
      final res = await req.close();
      final firstData = Completer<void>();
      final sub = res.listen((_) {
        if (!firstData.isCompleted) firstData.complete();
      }, onError: (_) {});
      await firstData.future;
      await sub.cancel();
      client.close(force: true);
      var line = '';
      for (var i = 0; i < 30; i++) {
        final snap = proxy.diagnosticsSnapshot();
        if (snap.isNotEmpty) line = snap.single;
        if (line.contains('lastErr=client-disconnect')) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(line, contains('lastErr=client-disconnect'));
      expect(upstreamRequests, lessThan(5));
    });
  });
}
