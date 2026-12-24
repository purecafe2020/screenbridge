import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/bilibili_resolver.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/magnet_models.dart';
import 'package:screenbridge_mobile/core/parse_diagnostics.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';
import 'package:screenbridge_mobile/core/range_proxy.dart';
import 'package:screenbridge_mobile/core/resolved_stream_cache.dart';
import 'package:screenbridge_mobile/core/rtmp.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';

void main() {
  group('A1 TLS 窄判定', () {
    test('裸 handshake/failed 不触发跳过校验', () {
      expect(isTlsCertError('SSL handshake failed'), isFalse);
      expect(isTlsCertError('TLS handshake failed'), isFalse);
      expect(isTlsCertError('tls: failed to connect'), isFalse);
      expect(
          isTlsCertError('HandshakeException: Connection terminated'), isFalse);
      expect(classifyMpvFailure('SSL handshake failed'),
          isNot(MpvFailureKind.tlsCert));
    });
    test('证书校验失败才算', () {
      expect(isTlsCertError('certificate verify failed'), isTrue);
      expect(isTlsCertError('TLS certificate verification failed'), isTrue);
      expect(isTlsCertError('self-signed certificate'), isTrue);
      expect(isTlsCertError('certificate has expired'), isTrue);
      expect(classifyMpvFailure('certificate verify failed'),
          MpvFailureKind.tlsCert);
    });
  });

  group('A2 range proxy 上游指令', () {
    test('直连/畸形显式 DIRECT，正常代理 PROXY', () {
      expect(rangeProxyDirective(null), 'DIRECT');
      expect(rangeProxyDirective(''), 'DIRECT');
      expect(rangeProxyDirective('not a proxy'), 'DIRECT');
      expect(rangeProxyDirective('socks5://127.0.0.1:1080'), 'DIRECT');
      expect(
          rangeProxyDirective('http://127.0.0.1:7890'), 'PROXY 127.0.0.1:7890');
      expect(rangeProxyDirective('http://user:pass@proxy.example.com'),
          'PROXY proxy.example.com:80');
    });
  });

  group('A3 私网/本机 + NO_PROXY', () {
    test('CGNAT/ULA/链路本地/0.0.0.0/8/尾点/单标签', () {
      for (final h in [
        '100.64.1.1',
        '100.127.255.255',
        'fd00::1',
        'fc12:3456::1',
        'fe80::1',
        'febf::1',
        '0.0.0.0',
        '0.1.2.3',
        'nas.',
        'router.home.arpa',
        'box.internal',
        'nas',
        'localhost.',
        '::ffff:192.168.1.1',
        '[fd00::1]',
      ]) {
        expect(isPrivateOrLocalHost(h), isTrue, reason: h);
      }
      for (final h in [
        '100.63.1.1',
        '100.128.1.1',
        '8.8.8.8',
        'example.com',
        '2001:db8::1'
      ]) {
        expect(isPrivateOrLocalHost(h), isFalse, reason: h);
      }
    });
    test('NO_PROXY 解析与匹配（含 CIDR/端口/<local>）', () {
      final patterns =
          parseNoProxyPatterns('example.com, .foo.cn:8080;10.0.0.0/8;<local>');
      expect(matchesNoProxy('a.example.com', patterns), isTrue);
      expect(matchesNoProxy('example.com', patterns), isTrue);
      expect(matchesNoProxy('x.foo.cn', patterns), isTrue);
      expect(matchesNoProxy('10.9.8.7', patterns), isTrue);
      expect(matchesNoProxy('11.0.0.1', patterns), isFalse);
      expect(matchesNoProxy('nas', patterns), isTrue);
      expect(matchesNoProxy('youtube.com', patterns), isFalse);
      expect(matchesNoProxy('anything.com', parseNoProxyPatterns('*')), isTrue);
    });
    test('playbackProxyUrl 尊重 bypassPatterns', () {
      const proxy = ProxyInfo('http://127.0.0.1:7890', 'env',
          bypassPatterns: ['example.com']);
      expect(
          playbackProxyUrl(
              url: 'https://cdn.example.com/v.mp4',
              variant: PlaybackVariant.normal,
              proxy: proxy),
          isNull);
      expect(
          playbackProxyUrl(
              url: 'https://www.youtube.com/watch',
              variant: PlaybackVariant.normal,
              proxy: proxy),
          'http://127.0.0.1:7890');
    });
  });

  group('A4 国内后缀 + .cn', () {
    test('新增后缀与 .cn TLD', () {
      for (final h in [
        'v.pipix.com',
        'www.yangshipin.cn',
        'b23.tv',
        'xhslink.com',
        'v.qq.com',
        'q.tencent.com',
        'pan.baidu.com',
        'www.alipan.com',
        'drive.quark.cn',
        'dl.xunlei.com',
        'cdn.example.cn',
        'example.cn.',
      ]) {
        expect(isDomesticCdnHost(h), isTrue, reason: h);
      }
      expect(isDomesticCdnHost('evil.cn.com'), isFalse);
      expect(isDomesticCdnHost('www.youtube.com'), isFalse);
      // pan.baidu.com 只认该子域，不整域 baidu.com
      expect(isDomesticCdnHost('www.baidu.com'), isFalse);
    });
  });

  group('A6 RTMP/magnet', () {
    test('HandshakeException 友好分类', () {
      final msg = friendlyRtmpConnectError(const HandshakeException('bad cert'),
          secure: true);
      expect(msg, contains('TLS'));
      expect(msg, isNot(contains('HandshakeException')));
    });
    test('https tracker 识别', () {
      expect(
          magnetHasHttpsTracker(
              'magnet:?xt=urn:btih:${'a' * 40}&tr=https%3A%2F%2Ftracker.example.com%2Fannounce'),
          isTrue);
      expect(
          magnetHasHttpsTracker(
              'magnet:?xt=urn:btih:${'a' * 40}&tr=udp%3A%2F%2Ftracker.example.com%3A1337'),
          isFalse);
    });
  });

  group('B9/B10/B11 看门狗与横幅', () {
    test('bufferingGrew 只认增长', () {
      expect(
          bufferingGrew(
              prevBuffered: const Duration(seconds: 5),
              buffered: const Duration(seconds: 5),
              prevPct: 40,
              pct: 40),
          isFalse);
      expect(
          bufferingGrew(
              prevBuffered: const Duration(seconds: 5),
              buffered: const Duration(seconds: 6),
              prevPct: 40,
              pct: 40),
          isTrue);
      expect(
          bufferingGrew(
              prevBuffered: Duration.zero,
              buffered: Duration.zero,
              prevPct: 40,
              pct: 41),
          isTrue);
    });
    test('stall watchdog: !playing 报错仍重连，用户暂停不重连', () {
      StallSample sample(
              {bool playing = true,
              bool userPaused = false,
              String? error,
              bool ended = false,
              int sec = 0}) =>
          StallSample(
            now: Duration(seconds: sec),
            position: Duration(seconds: sec),
            playing: playing,
            buffering: false,
            isLive: true,
            error: error,
            ended: ended,
            userPaused: userPaused,
          );
      final w = StallWatchdog();
      w.onSample(sample(sec: 0));
      w.onSample(sample(sec: 1)); // established
      final d = w.onSample(sample(playing: false, error: 'boom', sec: 2));
      expect(d.kind, StallActionKind.reopen);

      final w2 = StallWatchdog();
      w2.onSample(sample(sec: 0));
      w2.onSample(sample(sec: 1));
      final d2 = w2.onSample(
          sample(playing: false, userPaused: true, ended: true, sec: 2));
      expect(d2.kind, StallActionKind.none);
    });
    test('横幅位置推进即清', () {
      expect(
          shouldClearFailureBanner(
              bannerShown: true,
              prevPosition: const Duration(seconds: 1),
              position: const Duration(seconds: 2)),
          isTrue);
      expect(
          shouldClearFailureBanner(
              bannerShown: true,
              prevPosition: const Duration(seconds: 2),
              position: const Duration(seconds: 2)),
          isFalse);
      expect(
          shouldClearFailureBanner(
              bannerShown: false,
              prevPosition: Duration.zero,
              position: const Duration(seconds: 2)),
          isFalse);
    });
  });

  group('B12 缓存诊断恢复 + fbcdn oe', () {
    test('diagnostics 落盘后恢复', () async {
      final dir = await Directory.systemTemp.createTemp('sb_cache_p1');
      addTearDown(() => dir.delete(recursive: true));
      final cache = ResolvedStreamCache(directoryProvider: () async => dir);
      await cache.put(
          'https://example.com/watch?v=1',
          const CachedResolvedStream(
            channels: [
              StreamChannel(name: 'a', url: 'https://cdn.example.com/a.mp4')
            ],
            sourceUrl: 'https://example.com/watch?v=1',
            diagnostics: 'youtube clients: VISIONOS pair 720p',
          ));
      // 新实例强制从 JSON 读
      final cache2 = ResolvedStreamCache(directoryProvider: () async => dir);
      final got = await cache2.get('https://example.com/watch?v=1');
      expect(got?.diagnostics, 'youtube clients: VISIONOS pair 720p');
    });
    test('oe= 十六进制过期', () {
      final expiry = streamExpiryOf(const [
        StreamChannel(
            name: 'a',
            url: 'https://video.xx.fbcdn.net/v.mp4?oe=6A000000&oh=sig'),
      ]);
      expect(expiry,
          DateTime.fromMillisecondsSinceEpoch(0x6A000000 * 1000, isUtc: true));
    });
  });

  group('C13 脱敏', () {
    test('Cookie 整行 / Bearer / 签名参数 / userinfo', () {
      final out = redactSecrets('Cookie: a=1; b=2; session=SECRET\n'
          'Authorization: Bearer TOKEN123\n'
          'url https://cdn.example.com/v?sig=SIG1&lsig=SIG2&pot=POT1&x=1\n'
          'https://user:pass@cdn.example.com/v?auth_key=AK&x-amz-signature=XS&key=K1&signature=S1');
      for (final secret in [
        'SECRET',
        'TOKEN123',
        'SIG1',
        'SIG2',
        'POT1',
        'pass@',
        'AK',
        'XS',
        'K1',
        'S1'
      ]) {
        expect(out, isNot(contains(secret)), reason: secret);
      }
      expect(out, contains('x=1'));
    });
    test('redactUrl 只留首段+端口', () {
      expect(
          redactUrlForDiagnostics(
              'https://cdn.example.com:8443/video/SECRETTOKEN/file.mp4?sig=x'),
          'https://cdn.example.com:8443/video/…');
      expect(
          redactUrlForDiagnostics(
              'https://rr1.googlevideo.com/videoplayback?sig=x'),
          'https://rr1.googlevideo.com/videoplayback');
    });
  });

  group('C15 畸形 JSON 不裸奔', () {
    test('Bilibili parse 畸形字段抛 StreamSourceException', () {
      expect(() => parseBiliView({'code': 0, 'data': 'oops'}),
          throwsA(isA<StreamSourceException>()));
      expect(
          () => parseBiliView({
                'code': '0',
                'data': {
                  'title': 1,
                  'pages': [
                    {'cid': 'x'}
                  ]
                }
              }),
          throwsA(isA<StreamSourceException>()));
      expect(() => parseBiliPlayStream({'code': 0, 'data': []}),
          throwsA(isA<StreamSourceException>()));
    });
  });

  group('D16 M3U/TXT/pipe 头', () {
    test('M3U resolver 解析 TXT 播单文本与抓取内容', () async {
      const txt = '央视,#genre#\nCCTV1,https://cdn.example.com/cctv1.m3u8\n';
      final pasted = await const M3uStreamResolver().resolve(txt);
      expect(pasted.channels.single.name, 'CCTV1');
      final fetched = await const M3uStreamResolver().resolve(
        'https://example.com/list.txt',
        client:
            MockClient((_) async => http.Response.bytes(utf8.encode(txt), 200)),
      );
      expect(fetched.channels.single.group, '央视');
    });
    test('splitPipeHeaders 畸形 % 不崩', () {
      final (url, headers) = splitPipeHeaders(
          'https://cdn.example.com/a.m3u8|User-Agent=100%zz&Referer=https://x/');
      expect(url, 'https://cdn.example.com/a.m3u8');
      expect(headers['User-Agent'], '100%zz');
    });
    test('pending headers 不串到下一条 EXTINF', () {
      const body = '#EXTM3U\n'
          '#EXTINF:-1,频道A\n'
          '#EXTVLCOPT:http-user-agent=UA-A\n'
          '#EXTINF:-1,频道B\n'
          'https://cdn.example.com/b.m3u8\n';
      final channels = parseM3u(body, '');
      expect(channels.single.name, '频道B');
      expect(channels.single.headers, isEmpty);
    });
  });

  group('D17 Bilibili 分集 + 封顶 GET', () {
    test('显式 p 超过 20 集', () {
      final pages =
          List.generate(30, (i) => BiliPage(cid: i + 1, part: 'P${i + 1}'));
      expect(selectBiliPages(pages).length, 20);
      expect(selectBiliPages(pages, explicitPart: 25).single.cid, 25);
      expect(biliExplicitPart('https://www.bilibili.com/video/BV1?p=25'), 25);
    });
    test('collect 并发封顶且保序', () async {
      var inFlight = 0;
      var maxInFlight = 0;
      final pages =
          List.generate(10, (i) => BiliPage(cid: i + 1, part: 'P${i + 1}'));
      final result = await collectBiliPartChannels(
        title: 'T',
        pages: pages,
        concurrency: 3,
        fetch: (page) async {
          inFlight++;
          maxInFlight = inFlight > maxInFlight ? inFlight : maxInFlight;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          inFlight--;
          return BiliPlayStream([
            BiliSegment(
                order: 1, url: 'https://cdn.example.com/${page.cid}.mp4')
          ]);
        },
      );
      expect(maxInFlight, lessThanOrEqualTo(3));
      expect(result.channels.map((c) => c.name).toList(),
          List.generate(10, (i) => 'T · P${i + 1}'));
    });
    test('cappedRangeGetStatus 不整包下载', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var sentChunks = 0;
      server.listen((req) async {
        req.response.statusCode = 200;
        // 忽略 Range，持续吐数据；客户端应读首块即断
        for (var i = 0; i < 100; i++) {
          try {
            req.response.add(List.filled(65536, 65));
            await req.response.flush();
            sentChunks++;
          } catch (_) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        try {
          await req.response.close();
        } catch (_) {}
      });
      final status = await cappedRangeGetStatus(
          'http://127.0.0.1:${server.port}/v.mp4',
          timeout: const Duration(seconds: 5));
      expect(status, 200);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(sentChunks, lessThan(50));
    });
  });

  group('D18 直链媒体形态', () {
    test('webm/mov/m4a 直链', () {
      expect(isDirectMediaUrl('https://cdn.example.com/a.webm?x=1'), isTrue);
      expect(isDirectMediaUrl('https://cdn.example.com/a.mov'), isTrue);
      expect(isDirectMediaUrl('https://cdn.example.com/a.m4a'), isTrue);
    });
  });

  test('jsonEncode sanity (cache file shape)', () {
    expect(jsonEncode({'a': 1}), '{"a":1}');
  });
}
