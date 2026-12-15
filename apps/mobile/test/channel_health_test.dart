import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/channel_health.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart' show StreamChannel;

/// 记录请求、可编排响应的假 fetcher（不碰网络）。
class FakeFetcher {
  FakeFetcher(this.handler);

  final Future<ChannelProbeResponse> Function(ChannelProbeRequest request)
      handler;
  final List<ChannelProbeRequest> requests = [];

  Future<ChannelProbeResponse> call(ChannelProbeRequest request) {
    requests.add(request);
    return handler(request);
  }

  List<String> get methods => [for (final r in requests) r.method];
}

ChannelProbeResponse resp(
  int status, {
  String contentType = '',
  List<int> body = const [],
}) {
  return ChannelProbeResponse(
    statusCode: status,
    headers: {if (contentType.isNotEmpty) 'content-type': contentType},
    bodyBytes: body,
  );
}

StreamChannel ch(String name, String url,
        {Map<String, String> headers = const {}}) =>
    StreamChannel(name: name, url: url, headers: headers);

void main() {
  group('纯分类 classifyChannelHealth', () {
    test('2xx 流形态快响应判 ok', () {
      final v = classifyChannelHealth(
        statusCode: 200,
        contentType: 'application/vnd.apple.mpegurl',
        headBytes: utf8.encode('#EXTM3U\n'),
        bodyChecked: true,
        latency: const Duration(milliseconds: 120),
      );
      expect(v.status, ChannelHealthStatus.ok);
      expect(v.reason, ChannelHealthReason.none);
    });

    test('slow 是严格大于阈值：等于阈值仍 ok', () {
      const threshold = Duration(seconds: 2);
      expect(
        classifyChannelHealth(
                statusCode: 206, latency: threshold, slowThreshold: threshold)
            .status,
        ChannelHealthStatus.ok,
      );
      expect(
        classifyChannelHealth(
                statusCode: 206,
                latency: threshold + const Duration(milliseconds: 1),
                slowThreshold: threshold)
            .status,
        ChannelHealthStatus.slow,
      );
    });

    test('HTTP 错误与未跟随的 3xx 判 dead/httpError', () {
      for (final code in [301, 403, 404, 410, 500, 503]) {
        final v = classifyChannelHealth(statusCode: code);
        expect(v.status, ChannelHealthStatus.dead, reason: '$code');
        expect(v.reason, ChannelHealthReason.httpError, reason: '$code');
      }
    });

    test('HTML 错误页判 dead/html：Content-Type 与首字节嗅探', () {
      expect(
        classifyChannelHealth(
                statusCode: 200, contentType: 'text/html; charset=utf-8')
            .reason,
        ChannelHealthReason.html,
      );
      // Content-Type 伪装成 octet-stream，首字节露馅。
      expect(
        classifyChannelHealth(
          statusCode: 200,
          contentType: 'application/octet-stream',
          headBytes: utf8.encode('<!DOCTYPE html><html>blocked</html>'),
          bodyChecked: true,
        ).reason,
        ChannelHealthReason.html,
      );
      // BOM + 前导空白 + 大小写。
      expect(
        classifyChannelHealth(
          statusCode: 200,
          headBytes: [0xEF, 0xBB, 0xBF, ...utf8.encode('  \n<HTML>')],
          bodyChecked: true,
        ).reason,
        ChannelHealthReason.html,
      );
    });

    test('超时/传输失败优先于状态码', () {
      expect(classifyChannelHealth(timedOut: true).reason,
          ChannelHealthReason.timeout);
      expect(classifyChannelHealth(statusCode: 200, networkError: true).reason,
          ChannelHealthReason.networkError);
      expect(classifyChannelHealth().reason, ChannelHealthReason.networkError);
    });

    test('GET 零字节判 emptyBody；HEAD 不读体不误判', () {
      expect(
        classifyChannelHealth(statusCode: 200, bodyChecked: true).reason,
        ChannelHealthReason.emptyBody,
      );
      expect(
        classifyChannelHealth(
                statusCode: 200, contentType: 'video/mp2t', bodyChecked: false)
            .status,
        ChannelHealthStatus.ok,
      );
    });

    test('looksLikeHtmlContent 不误杀清单/TS/DASH', () {
      expect(looksLikeHtmlContent(headBytes: utf8.encode('#EXTM3U')), isFalse);
      expect(looksLikeHtmlContent(headBytes: [0x47, 0x40, 0x11]), isFalse);
      expect(
          looksLikeHtmlContent(
              contentType: 'application/dash+xml',
              headBytes: utf8.encode('<?xml?><MPD>')),
          isFalse);
    });

    test('isStreamContentType 只认无歧义形态', () {
      expect(isStreamContentType('video/mp2t'), isTrue);
      expect(isStreamContentType('application/x-mpegurl'), isTrue);
      expect(isStreamContentType('audio/mpeg'), isTrue);
      expect(isStreamContentType('application/octet-stream'), isFalse);
      expect(isStreamContentType(''), isFalse);
      expect(isStreamContentType('text/html'), isFalse);
    });
  });

  group('ChannelHealthChecker 探活策略（假 fetcher）', () {
    test('默认并发 8、总时限 6s、slow 阈值 2s', () {
      final checker = ChannelHealthChecker(
          fetcher: FakeFetcher(
        (_) async => resp(200, contentType: 'video/mp2t'),
      ).call);
      expect(checker.concurrency, 8);
      expect(checker.perChannelTimeout, const Duration(seconds: 6));
      expect(checker.slowThreshold, const Duration(seconds: 2));
    });

    test('HEAD 2xx + 流 Content-Type 直接判活，只发一次请求', () async {
      final fake = FakeFetcher(
          (_) async => resp(200, contentType: 'application/x-mpegurl'));
      final checker = ChannelHealthChecker(fetcher: fake.call);
      final r = await checker.checkOne(ch('央视', 'https://e/live.m3u8',
          headers: {'Referer': 'https://e/', 'Range': 'bytes=5-9'}));
      expect(r.status, ChannelHealthStatus.ok);
      expect(r.method, 'HEAD');
      expect(r.statusCode, 200);
      expect(fake.methods, ['HEAD']);
      // 频道播放头透传；HEAD 不带 Range（旧 Range 被剥掉）。
      expect(fake.requests.single.headers['Referer'], 'https://e/');
      expect(fake.requests.single.headers.containsKey('Range'), isFalse);
    });

    test('HEAD 被拒（403/405）回退 Range GET 定论，不误判死', () async {
      for (final headStatus in [403, 405, 501]) {
        final fake = FakeFetcher((req) async => req.method == 'HEAD'
            ? resp(headStatus)
            : resp(200,
                contentType: 'application/octet-stream',
                body: utf8.encode('#EXTM3U\n#EXT-X-STREAM-INF')));
        final checker = ChannelHealthChecker(fetcher: fake.call);
        final r = await checker.checkOne(ch('x', 'https://e/live.m3u8'));
        expect(r.status, ChannelHealthStatus.ok, reason: 'HEAD $headStatus');
        expect(r.method, 'GET');
        expect(fake.methods, ['HEAD', 'GET']);
        expect(fake.requests.last.headers['Range'], 'bytes=0-1023');
      }
    });

    test('HEAD Content-Type 含糊时 GET 嗅探，HTML 错误页判死', () async {
      final fake = FakeFetcher((req) async => req.method == 'HEAD'
          ? resp(200, contentType: 'application/octet-stream')
          : resp(200,
              contentType: 'application/octet-stream',
              body: utf8.encode('<html><body>防盗链</body></html>')));
      final checker = ChannelHealthChecker(fetcher: fake.call);
      final r = await checker.checkOne(ch('x', 'https://e/live.ts'));
      expect(r.status, ChannelHealthStatus.dead);
      expect(r.reason, ChannelHealthReason.html);
      expect(fake.methods, ['HEAD', 'GET']);
    });

    test('HEAD 明示 text/html 直接判死，不再 GET', () async {
      final fake =
          FakeFetcher((_) async => resp(200, contentType: 'text/html'));
      final checker = ChannelHealthChecker(fetcher: fake.call);
      final r = await checker.checkOne(ch('x', 'https://e/live.m3u8'));
      expect(r.reason, ChannelHealthReason.html);
      expect(fake.methods, ['HEAD']);
    });

    test('HEAD 与 GET 都 404 判 dead/httpError 并保留状态码', () async {
      final fake = FakeFetcher((_) async => resp(404));
      final checker = ChannelHealthChecker(fetcher: fake.call);
      final r = await checker.checkOne(ch('x', 'https://e/gone.m3u8'));
      expect(r.status, ChannelHealthStatus.dead);
      expect(r.reason, ChannelHealthReason.httpError);
      expect(r.statusCode, 404);
      expect(fake.methods, ['HEAD', 'GET']);
    });

    test('HEAD 传输失败但 GET 成功判活；两者都失败判 networkError', () async {
      final recovering = FakeFetcher((req) async {
        if (req.method == 'HEAD') throw Exception('connection reset');
        return resp(206, contentType: 'video/mp2t', body: [0x47, 0x40]);
      });
      final r1 = await ChannelHealthChecker(fetcher: recovering.call)
          .checkOne(ch('x', 'https://e/live.ts'));
      expect(r1.status, ChannelHealthStatus.ok);

      final down = FakeFetcher((_) async => throw Exception('dns fail'));
      final r2 = await ChannelHealthChecker(fetcher: down.call)
          .checkOne(ch('x', 'https://e/live.ts'));
      expect(r2.status, ChannelHealthStatus.dead);
      expect(r2.reason, ChannelHealthReason.networkError);
      expect(r2.statusCode, isNull);
    });

    test('总时限耗尽判 timeout：HEAD 子时限后 GET 仍有机会', () async {
      final never = Completer<ChannelProbeResponse>();
      final fake = FakeFetcher((_) => never.future);
      final checker = ChannelHealthChecker(
        fetcher: fake.call,
        perChannelTimeout: const Duration(milliseconds: 90),
        headTimeout: const Duration(milliseconds: 30),
      );
      final sw = Stopwatch()..start();
      final r = await checker.checkOne(ch('x', 'https://e/hang.m3u8'));
      sw.stop();
      expect(r.status, ChannelHealthStatus.dead);
      expect(r.reason, ChannelHealthReason.timeout);
      // HEAD 挂住不吃光预算：GET 也被尝试，总耗时约等于总时限。
      expect(fake.methods, ['HEAD', 'GET']);
      expect(sw.elapsed, lessThan(const Duration(milliseconds: 400)));
      expect(r.latency, greaterThanOrEqualTo(const Duration(milliseconds: 80)));
    });

    test('响应慢于阈值判 slow', () async {
      final fake = FakeFetcher((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 70));
        return resp(200, contentType: 'video/mp2t');
      });
      final checker = ChannelHealthChecker(
        fetcher: fake.call,
        slowThreshold: const Duration(milliseconds: 30),
      );
      final r = await checker.checkOne(ch('x', 'https://e/slow.ts'));
      expect(r.status, ChannelHealthStatus.slow);
      expect(r.isAlive, isTrue);
    });

    test('非法/非 http 地址不发请求：invalidUrl / unsupportedScheme', () async {
      final fake =
          FakeFetcher((_) async => resp(200, contentType: 'video/mp2t'));
      final checker = ChannelHealthChecker(fetcher: fake.call);
      expect((await checker.checkOne(ch('a', ''))).reason,
          ChannelHealthReason.invalidUrl);
      expect((await checker.checkOne(ch('b', 'not a url'))).reason,
          ChannelHealthReason.invalidUrl);
      expect((await checker.checkOne(ch('c', 'http:///no-host'))).reason,
          ChannelHealthReason.invalidUrl);
      final rtmp = await checker.checkOne(ch('d', 'rtmp://e/live'));
      expect(rtmp.reason, ChannelHealthReason.unsupportedScheme);
      expect(fake.requests, isEmpty);
    });

    test('构造参数校验', () {
      expect(() => ChannelHealthChecker(concurrency: 0), throwsArgumentError);
      expect(() => ChannelHealthChecker(perChannelTimeout: Duration.zero),
          throwsArgumentError);
      expect(() => ChannelHealthChecker(maxHeadBytes: 0), throwsArgumentError);
    });
  });

  group('批量 checkAll', () {
    test('并发上限生效且确实并行，结果顺序与输入一致', () async {
      var inFlight = 0;
      var maxInFlight = 0;
      final fake = FakeFetcher((req) async {
        inFlight++;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        inFlight--;
        return resp(200, contentType: 'video/mp2t');
      });
      final checker = ChannelHealthChecker(fetcher: fake.call, concurrency: 4);
      final channels = [
        for (var i = 0; i < 20; i++) ch('频道$i', 'https://e/$i.ts'),
      ];
      var progressed = 0;
      final results =
          await checker.checkAll(channels, onResult: (_) => progressed++);
      expect(maxInFlight, lessThanOrEqualTo(4));
      expect(maxInFlight, greaterThanOrEqualTo(2));
      expect(results.map((r) => r.name), [for (var i = 0; i < 20; i++) '频道$i']);
      expect(results.every((r) => r.status == ChannelHealthStatus.ok), isTrue);
      expect(progressed, 20);
    });

    test('同 URL 只探一次，各频道保留自己的名字', () async {
      final fake =
          FakeFetcher((_) async => resp(200, contentType: 'video/mp2t'));
      final checker = ChannelHealthChecker(fetcher: fake.call);
      final results = await checker.checkAll([
        ch('甲', 'https://e/same.ts'),
        ch('乙', 'https://e/same.ts'),
        ch('丙', 'https://e/other.ts'),
      ]);
      expect(fake.requests, hasLength(2));
      expect(results.map((r) => r.name), ['甲', '乙', '丙']);
    });

    test('空列表返回空', () async {
      final checker = ChannelHealthChecker(
          fetcher: FakeFetcher((_) async => resp(200)).call);
      expect(await checker.checkAll(const []), isEmpty);
    });

    test('汇总计数', () async {
      final fake = FakeFetcher((req) async {
        if (req.uri.path.contains('dead')) return resp(404);
        if (req.uri.path.contains('slow')) {
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
        return resp(200, contentType: 'video/mp2t');
      });
      final checker = ChannelHealthChecker(
        fetcher: fake.call,
        slowThreshold: const Duration(milliseconds: 30),
      );
      final results = await checker.checkAll([
        ch('a', 'https://e/ok.ts'),
        ch('b', 'https://e/slow.ts'),
        ch('c', 'https://e/dead.ts'),
      ]);
      final s = summarizeChannelHealth(results);
      expect((s.ok, s.slow, s.dead, s.alive, s.total), (1, 1, 1, 2, 3));
    });
  });

  group('缓存 TTL 与序列化', () {
    ChannelHealthResult sample({
      String url = 'https://e/live.ts',
      ChannelHealthStatus status = ChannelHealthStatus.ok,
      ChannelHealthReason reason = ChannelHealthReason.none,
    }) {
      return ChannelHealthResult(
        url: url,
        name: '央视',
        status: status,
        reason: reason,
        latency: const Duration(milliseconds: 123),
        checkedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        statusCode: 200,
        contentType: 'video/mp2t',
        method: 'HEAD',
      );
    }

    test('TTL 内命中、到期失效（age >= ttl）', () {
      var now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      final cache = ChannelHealthCache(
        ttl: const Duration(minutes: 10),
        now: () => now,
      );
      cache.put(sample());
      expect(cache.get('https://e/live.ts'), isNotNull);
      now = now.add(const Duration(minutes: 9, seconds: 59));
      expect(cache.get('https://e/live.ts'), isNotNull);
      now = now.add(const Duration(seconds: 1));
      expect(cache.get('https://e/live.ts'), isNull);
      expect(cache.length, 0);
    });

    test('结果 JSON 往返字段不丢', () {
      final original = sample(
          status: ChannelHealthStatus.dead, reason: ChannelHealthReason.html);
      final restored = ChannelHealthResult.fromJson(
          jsonDecode(jsonEncode(original.toJson())) as Map<String, dynamic>);
      expect(restored, original);
    });

    test('缓存 encode/decode 往返且 TTL 不因重启刷新', () {
      var now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      final cache =
          ChannelHealthCache(ttl: const Duration(minutes: 10), now: () => now);
      cache.put(sample());
      final text = cache.encode();

      // 9 分钟后“重启”解码：仍命中，但再过 1 分钟必须过期。
      now = now.add(const Duration(minutes: 9));
      final restored = ChannelHealthCache.decode(text,
          ttl: const Duration(minutes: 10), now: () => now);
      expect(restored.get('https://e/live.ts')?.name, '央视');
      now = now.add(const Duration(minutes: 1));
      expect(restored.get('https://e/live.ts'), isNull);
    });

    test('坏缓存内容降级为空缓存，坏条目跳过', () {
      expect(ChannelHealthCache.decode('not json').length, 0);
      expect(ChannelHealthCache.decode('[]').length, 0);
      final cache = ChannelHealthCache.fromJson({
        'v': 1,
        'entries': [
          {
            'storedAtMs': 1,
            'result': {'name': '缺 url'}
          },
          'garbage',
          {
            'storedAtMs': DateTime.now().millisecondsSinceEpoch,
            'result': sample().toJson(),
          },
        ],
      });
      expect(cache.length, 1);
      expect(cache.get('https://e/live.ts'), isNotNull);
    });

    test('检查器命中缓存不发请求；useCache:false 强制重查', () async {
      final fake =
          FakeFetcher((_) async => resp(200, contentType: 'video/mp2t'));
      final checker = ChannelHealthChecker(fetcher: fake.call);
      await checker.checkOne(ch('甲', 'https://e/a.ts'));
      final again = await checker.checkOne(ch('甲改名', 'https://e/a.ts'));
      expect(fake.requests, hasLength(1));
      expect(again.name, '甲改名');
      await checker.checkOne(ch('甲', 'https://e/a.ts'), useCache: false);
      expect(fake.requests, hasLength(2));
    });

    test('定论（httpError）进缓存，瞬态（timeout）不进缓存', () async {
      final deadFake = FakeFetcher((_) async => resp(404));
      final deadChecker = ChannelHealthChecker(fetcher: deadFake.call);
      await deadChecker.checkOne(ch('x', 'https://e/dead.ts'));
      await deadChecker.checkOne(ch('x', 'https://e/dead.ts'));
      // HEAD+GET 共 2 次，第二次命中缓存不再发。
      expect(deadFake.requests, hasLength(2));

      final never = Completer<ChannelProbeResponse>();
      final hangFake = FakeFetcher((_) => never.future);
      final hangChecker = ChannelHealthChecker(
        fetcher: hangFake.call,
        perChannelTimeout: const Duration(milliseconds: 40),
        headTimeout: const Duration(milliseconds: 10),
      );
      final r1 = await hangChecker.checkOne(ch('y', 'https://e/hang.ts'));
      expect(r1.reason, ChannelHealthReason.timeout);
      await hangChecker.checkOne(ch('y', 'https://e/hang.ts'));
      // 两轮都真探了（每轮 HEAD+GET），瞬态结论不缓存。
      expect(hangFake.requests, hasLength(4));
    });
  });
}
