// 缺陷 1/2/8 回归测试（2026-12-14）：
// 1. 直播卡顿看门狗 + 同频道重开（退避/次数封顶）
// 2. 录制单段失败交付部分文件 + media-sequence 回退不假死
// 8. 探针与 mpv 共用同一代理出口决策
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';

void main() {
  group('缺陷1 StallWatchdog 直播卡顿判定', () {
    StallSample sample(
      int nowSec, {
      int posSec = 0,
      bool playing = true,
      bool buffering = false,
      bool isLive = true,
      String? error,
      bool ended = false,
    }) =>
        StallSample(
          now: Duration(seconds: nowSec),
          position: Duration(seconds: posSec),
          playing: playing,
          buffering: buffering,
          isLive: isLive,
          error: error,
          ended: ended,
        );

    StallWatchdog established() {
      final w = StallWatchdog();
      w.onSample(sample(0, posSec: 10)); // 建基线
      w.onSample(sample(1, posSec: 11)); // 推进 = 已出画
      expect(w.established, isTrue);
      return w;
    }

    test('首次出画前不触发（归 UI 回退阶梯）', () {
      final w = StallWatchdog();
      expect(w.onSample(sample(0)).kind, StallActionKind.none);
      expect(w.onSample(sample(30)).kind, StallActionKind.none);
      expect(
          w.onSample(sample(31, error: 'Failed to open')).kind,
          StallActionKind.none);
    });

    test('位置不推进超阈值 → 重开同频道，退避从 base 起', () {
      final w = established();
      expect(w.onSample(sample(5, posSec: 11)).kind, StallActionKind.none);
      final d = w.onSample(sample(9, posSec: 11)); // 距上次推进 8s
      expect(d.kind, StallActionKind.reopen);
      expect(d.reason, StallReason.positionStalled);
      expect(d.attempt, 1);
      expect(d.delay, const Duration(seconds: 1));
      expect(w.awaitingRecovery, isTrue);
    });

    test('持续缓冲超阈值 → bufferingProlonged', () {
      final w = StallWatchdog(
        stallThreshold: const Duration(seconds: 60),
        bufferingThreshold: const Duration(seconds: 12),
      );
      w.onSample(sample(0, posSec: 10));
      w.onSample(sample(1, posSec: 11));
      expect(w.onSample(sample(2, posSec: 11, buffering: true)).kind,
          StallActionKind.none);
      final d = w.onSample(sample(14, posSec: 11, buffering: true));
      expect(d.kind, StallActionKind.reopen);
      expect(d.reason, StallReason.bufferingProlonged);
    });

    test('直播中 mpv 报错 / 流结束立即重开，不等阈值', () {
      final w = established();
      final d = w.onSample(sample(2, posSec: 11, error: 'HTTP error 403'));
      expect(d.kind, StallActionKind.reopen);
      expect(d.reason, StallReason.playerError);

      final w2 = established();
      final d2 = w2.onSample(sample(2, posSec: 11, ended: true));
      expect(d2.kind, StallActionKind.reopen);
      expect(d2.reason, StallReason.streamEnded);
    });

    test('点播与用户暂停不重开', () {
      final w = established();
      expect(w.onSample(sample(60, posSec: 11, isLive: false)).kind,
          StallActionKind.none);
      expect(w.onSample(sample(120, posSec: 11, playing: false)).kind,
          StallActionKind.none);
      // 恢复播放后基线已刷新，不被旧时间戳误判
      expect(w.onSample(sample(121, posSec: 11)).kind, StallActionKind.none);
    });

    test('退避指数增长封顶，次数封顶后诚实放弃', () {
      expect(stallBackoffDelay(1), const Duration(seconds: 1));
      expect(stallBackoffDelay(2), const Duration(seconds: 2));
      expect(stallBackoffDelay(3), const Duration(seconds: 4));
      expect(stallBackoffDelay(10), const Duration(seconds: 30));

      final w = StallWatchdog(maxAttempts: 2);
      w.onSample(sample(0, posSec: 10));
      w.onSample(sample(1, posSec: 11));
      var d = w.onSample(sample(2, posSec: 11, error: 'boom'));
      expect((d.kind, d.attempt, d.delay),
          (StallActionKind.reopen, 1, const Duration(seconds: 1)));
      // 退避抑制期内重复报错不叠加
      expect(w.onSample(sample(2, posSec: 11, error: 'boom')).kind,
          StallActionKind.none);
      d = w.onSample(sample(4, posSec: 0, error: 'boom again'));
      expect((d.kind, d.attempt, d.delay),
          (StallActionKind.reopen, 2, const Duration(seconds: 2)));
      d = w.onSample(sample(10, posSec: 0, error: 'still boom'));
      expect(d.kind, StallActionKind.giveUp);
      expect(d.attempt, 2);
      expect(w.gaveUp, isTrue);
      // 放弃后不再重复报
      expect(w.onSample(sample(20, posSec: 0, error: 'boom')).kind,
          StallActionKind.none);
      final status = formatStallStatus(d, maxAttempts: 2);
      expect(status, contains('2'));
    });

    test('重开后推进恢复；持续健康够久清零计数', () {
      final w = StallWatchdog(
          healthyResetAfter: const Duration(seconds: 10));
      w.onSample(sample(0, posSec: 10));
      w.onSample(sample(1, posSec: 11));
      w.onSample(sample(2, posSec: 11, error: 'boom'));
      expect(w.attempts, 1);
      w.onSample(sample(4, posSec: 0)); // 重开后建基线
      w.onSample(sample(5, posSec: 1)); // 推进 = 恢复
      expect(w.awaitingRecovery, isFalse);
      expect(w.attempts, 1, reason: '刚恢复不清零，防抖动源无限重连');
      for (var t = 6; t <= 16; t++) {
        w.onSample(sample(t, posSec: t - 4));
      }
      expect(w.attempts, 0);
    });

    test('位置大幅回退（回直播边缘）重建基线不误判', () {
      final w = established();
      expect(w.onSample(sample(30, posSec: 2)).kind, StallActionKind.none);
      expect(w.onSample(sample(31, posSec: 3)).kind, StallActionKind.none);
    });
  });

  group('缺陷2 录制部分交付与序号回退', () {
    HlsRecorder recorder(http.Client client) => HlsRecorder(
          client: client,
          pollInterval: Duration.zero,
          segmentRetryDelay: Duration.zero,
        );

    test('planNextSequence：正常等待/前跳/回退/同序号换 URL', () {
      MediaPlaylist pl(int seq, List<String> urls) => MediaPlaylist(
            mediaSequence: seq,
            endList: false,
            segments: [
              for (var i = 0; i < urls.length; i++)
                HlsSegment(url: urls[i], sequence: seq + i),
            ],
          );
      // 暂无新段：游标 = lastSeq+1，正常等待
      var plan = planNextSequence(nextSeq: 103, playlist: pl(100, ['a', 'b', 'c']));
      expect((plan.cursor, plan.discontinuity), (103, false));
      // 窗口前跳：整窗新段
      plan = planNextSequence(nextSeq: 103, playlist: pl(110, ['x', 'y']));
      expect((plan.cursor, plan.discontinuity), (103, false));
      // 序号回退（源重启）：重置游标继续录
      plan = planNextSequence(nextSeq: 500, playlist: pl(0, ['a', 'b']));
      expect((plan.cursor, plan.discontinuity), (0, true));
      // 同序号换 URL：不连续
      plan = planNextSequence(
        nextSeq: 102,
        playlist: pl(100, ['new-a', 'new-b', 'new-c']),
        knownSegmentUrls: {100: 'old-a', 101: 'old-b'},
      );
      expect((plan.cursor, plan.discontinuity), (100, true));
    });

    test('单段 404 不作废整段录像：交付其余分段并标 partial', () async {
      const playlist = '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:6\n'
          '#EXT-X-MEDIA-SEQUENCE:0\n'
          '#EXTINF:6.0,\nseg0.ts\n'
          '#EXTINF:6.0,\nseg1.ts\n'
          '#EXTINF:6.0,\nseg2.ts\n'
          '#EXT-X-ENDLIST\n';
      final client = MockClient((req) async {
        switch (req.url.path) {
          case '/live.m3u8':
            return http.Response(playlist, 200);
          case '/seg0.ts':
            return http.Response.bytes(utf8.encode('AAAA'), 200);
          case '/seg1.ts':
            return http.Response('gone', 404);
          case '/seg2.ts':
            return http.Response.bytes(utf8.encode('CCCC'), 200);
          default:
            return http.Response('not found', 404);
        }
      });
      final rec = recorder(client);
      final file = await rec.start('https://example.com/live.m3u8');
      expect(await file.readAsString(), 'AAAACCCC');
      expect(rec.stats.segments, 2);
      expect(rec.stats.failedSegments, 1);
      expect(rec.stats.partial, isTrue);
      expect(rec.hasPartialFailure, isTrue);
      expect(rec.lastFailureDiagnostic, contains('1'));
    });

    test('全部分段失败：无可交付，如实抛错', () async {
      const playlist = '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:6\n'
          '#EXTINF:6.0,\nseg0.ts\n'
          '#EXT-X-ENDLIST\n';
      final client = MockClient((req) async =>
          req.url.path.endsWith('.m3u8')
              ? http.Response(playlist, 200)
              : http.Response('gone', 404));
      final rec = recorder(client);
      await expectLater(rec.start('https://example.com/live.m3u8'),
          throwsA(isA<StreamSourceException>()));
      expect(rec.stats.failedSegments, 1);
    });

    test('直播 media-sequence 回退：按不连续继续录不假死', () async {
      var playlistCalls = 0;
      final client = MockClient((req) async {
        switch (req.url.path) {
          case '/live.m3u8':
            playlistCalls++;
            if (playlistCalls <= 2) {
              return http.Response(
                  '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
                  '#EXT-X-MEDIA-SEQUENCE:100\n'
                  '#EXTINF:6.0,\na100.ts\n#EXTINF:6.0,\na101.ts\n',
                  200);
            }
            // 源重启：序号回退到 0，随后结束
            return http.Response(
                '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
                '#EXT-X-MEDIA-SEQUENCE:0\n'
                '#EXTINF:6.0,\nb0.ts\n#EXTINF:6.0,\nb1.ts\n'
                '#EXT-X-ENDLIST\n',
                200);
          case '/a100.ts':
            return http.Response.bytes(utf8.encode('A100'), 200);
          case '/a101.ts':
            return http.Response.bytes(utf8.encode('A101'), 200);
          case '/b0.ts':
            return http.Response.bytes(utf8.encode('B0'), 200);
          case '/b1.ts':
            return http.Response.bytes(utf8.encode('B1'), 200);
          default:
            return http.Response('not found', 404);
        }
      });
      final rec = recorder(client);
      final file = await rec.start('https://example.com/live.m3u8')
          .timeout(const Duration(seconds: 10));
      expect(await file.readAsString(), 'A100A101B0B1');
      expect(rec.stats.discontinuities, 1);
      expect(rec.stats.segments, 4);
    });

    test('录到内容后清单持续失败：交付部分文件不抛错', () async {
      var playlistCalls = 0;
      final client = MockClient((req) async {
        if (req.url.path == '/live.m3u8') {
          playlistCalls++;
          if (playlistCalls <= 2) {
            return http.Response(
                '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
                '#EXT-X-MEDIA-SEQUENCE:0\n'
                '#EXTINF:6.0,\nseg0.ts\n',
                200);
          }
          return http.Response('server error', 500);
        }
        return http.Response.bytes(utf8.encode('DATA'), 200);
      });
      final rec = HlsRecorder(
        client: client,
        pollInterval: Duration.zero,
        segmentRetryDelay: Duration.zero,
        maxPlaylistFailures: 1,
      );
      final file = await rec.start('https://example.com/live.m3u8')
          .timeout(const Duration(seconds: 10));
      expect(await file.readAsString(), 'DATA');
      expect(rec.stats.partial, isTrue);
      expect(rec.lastFailureDiagnostic, contains('500'));
    });
  });

  group('缺陷8 探针与 mpv 出口一致', () {
    const proxy = ProxyInfo('http://127.0.0.1:7890', 'registry');

    test('playbackProxyUrl 与 shouldUseSystemProxy 判定一致', () {
      final cases = <(String, PlaybackVariant)>[
        ('https://video.twimg.com/a.m3u8', PlaybackVariant.normal),
        ('https://video.twimg.com/a.m3u8', PlaybackVariant.noProxy),
        ('https://video.twimg.com/a.m3u8', PlaybackVariant.minimalHeaders),
        ('https://cdn.douyinvod.com/a.mp4', PlaybackVariant.normal),
        ('https://upos.bilivideo.com/a.m4s', PlaybackVariant.normal),
        ('http://127.0.0.1:8090/s', PlaybackVariant.normal),
        ('https://example.com/v.mp4', PlaybackVariant.normal),
      ];
      for (final (url, variant) in cases) {
        final viaDecision =
            playbackProxyUrl(url: url, variant: variant, proxy: proxy);
        final mpvWouldUse = shouldUseSystemProxy(
            url: url, variant: variant, hasProxy: true);
        expect(viaDecision != null, mpvWouldUse, reason: '$url $variant');
        if (mpvWouldUse) expect(viaDecision, proxy.url);
      }
      // 无系统代理时永远直连
      expect(
          playbackProxyUrl(
              url: 'https://example.com/v.mp4',
              variant: PlaybackVariant.normal,
              proxy: null),
          isNull);
    });

    test('dartProxyDirective', () {
      expect(dartProxyDirective(null), 'DIRECT');
      expect(dartProxyDirective(''), 'DIRECT');
      expect(dartProxyDirective('http://127.0.0.1:7890'),
          'PROXY 127.0.0.1:7890');
      expect(dartProxyDirective('http://proxy.example.com'),
          'PROXY proxy.example.com:80');
    });

    test('探针经同一代理发请求；国内/noProxy 直连', () async {
      final seenProxy = <String?>[];
      http.Client factory(String? proxyUrl) {
        seenProxy.add(proxyUrl);
        return MockClient((req) async =>
            http.Response('#EXTM3U\n#EXT-X-VERSION:3\n', 200));
      }

      Future<ProxyInfo?> detector() async => proxy;

      var result = await probePlaybackUrl('https://video.twimg.com/a.m3u8',
          proxyDetector: detector, clientFactory: factory);
      expect(result.kind, ProbeContentKind.hlsPlaylist);
      expect(result.proxyUsed, isTrue);
      expect(result.proxyDescription, 'registry:127.0.0.1');
      expect(seenProxy.last, proxy.url);

      result = await probePlaybackUrl('https://cdn.douyinvod.com/a.m3u8',
          proxyDetector: detector, clientFactory: factory);
      expect(result.proxyUsed, isFalse);
      expect(result.proxyDescription, 'registry:127.0.0.1(bypassed)');
      expect(seenProxy.last, isNull);

      result = await probePlaybackUrl('https://video.twimg.com/a.m3u8',
          variant: PlaybackVariant.noProxy,
          proxyDetector: detector,
          clientFactory: factory);
      expect(result.proxyUsed, isFalse);
      expect(seenProxy.last, isNull);
    });
  });
}
