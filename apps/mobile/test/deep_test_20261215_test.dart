import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/bilibili_resolver.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';
import 'package:screenbridge_mobile/core/web_page.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';
import 'package:screenbridge_mobile/core/range_proxy.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';

void main() {
  deepTestBiliFb();
  group('completedDecision 连播守卫（B站提前 EOF 跳集）', () {
    test('位置接近总时长才连播', () {
      expect(
          completedDecision(
              position: const Duration(minutes: 29, seconds: 58),
              duration: const Duration(minutes: 30)),
          CompletedDecision.advance);
    });
    test('播 8 分钟总长 30 分钟 completed 是断流恢复', () {
      expect(
          completedDecision(
              position: const Duration(minutes: 8),
              duration: const Duration(minutes: 30)),
          CompletedDecision.recoverPrematureEnd);
    });
    test('直播时长未知忽略', () {
      expect(
          completedDecision(
              position: const Duration(minutes: 8), duration: Duration.zero),
          CompletedDecision.ignore);
    });
    test('刚开播 completed 忽略不误恢复', () {
      expect(
          completedDecision(
              position: const Duration(seconds: 2),
              duration: const Duration(minutes: 30)),
          CompletedDecision.ignore);
    });
  });

  group('VOD 中途断流恢复（X ffurl_read / 四平台解码错误）', () {
    bool should(String error, {int recoveries = 0, int posSec = 66}) =>
        shouldRecoverVodInterruption(
          error: error,
          hasExternalAudio: false,
          isVod: true,
          position: Duration(seconds: posSec),
          recoveries: recoveries,
          lastRecoveryPosition: Duration.zero,
          inFlight: false,
        );
    test('tcp ffurl_read 点播可恢复', () {
      expect(should('tcp: ffurl_read returned 0xffffff76'), isTrue);
      expect(isNetworkReadError('Connection reset by peer'), isTrue);
    });
    test('音频解码错误仍可恢复', () {
      expect(should('Error decoding audio.'), isTrue);
    });
    test('无关错误不恢复、次数封顶', () {
      expect(should('Failed to recognize file format'), isFalse);
      expect(should('Error decoding audio.', recoveries: 3), isFalse);
    });
  });

  group('瞬时警告清除（抖音挂 19 分钟）', () {
    test('越过出错点 20 秒清除', () {
      expect(
          shouldClearTransientAudioWarning(
              errorPosition: const Duration(seconds: 66),
              position: const Duration(seconds: 90)),
          isTrue);
      expect(
          shouldClearTransientAudioWarning(
              errorPosition: const Duration(seconds: 66),
              position: const Duration(seconds: 70)),
          isFalse);
      expect(
          shouldClearTransientAudioWarning(
              errorPosition: null, position: const Duration(minutes: 5)),
          isFalse);
    });
  });

  group('range-proxy 中转门控（IG/Reddit/微博）', () {
    PlaybackProbeResult probe(ProbeContentKind k, int code) =>
        PlaybackProbeResult(kind: k, statusCode: code, finalHost: 'x');
    test('单文件 206 可中转，HLS/非206 不可', () {
      expect(probeSupportsRangeProxyFallback(probe(ProbeContentKind.mp4, 206)),
          isTrue);
      expect(probeSupportsRangeProxyFallback(probe(ProbeContentKind.ts, 206)),
          isTrue);
      expect(
          probeSupportsRangeProxyFallback(
              probe(ProbeContentKind.hlsPlaylist, 206)),
          isFalse);
      expect(probeSupportsRangeProxyFallback(probe(ProbeContentKind.mp4, 200)),
          isFalse);
      expect(probeSupportsRangeProxyFallback(null), isFalse);
    });
    test('中转头清洗剔除 Accept-Encoding', () {
      final h = sanitizedProxyHeaders(
          {'Accept-Encoding': 'gzip', 'Referer': 'https://x/'});
      expect(h.containsKey('Accept-Encoding'), isFalse);
      expect(h['Referer'], 'https://x/');
    });
  });

  group('从当前播放点截取/推流分段跳点', () {
    final segs = [
      for (var i = 0; i < 10; i++)
        HlsSegment(url: 's$i.ts', sequence: 100 + i, durationSec: 6),
    ];
    test('偏移落在覆盖分段', () {
      expect(hlsSequenceAtOffset(segs, 0), 100);
      expect(hlsSequenceAtOffset(segs, 13), 102);
      expect(hlsSequenceAtOffset(segs, 59), 109);
      expect(hlsSequenceAtOffset(segs, 999), 109);
    });
  });

  test('默认 UA 不是 mpv 字面量', () {
    expect(defaultPlaybackUserAgent, isNot('mpv'));
    expect(defaultPlaybackUserAgent, contains('Mozilla/5.0'));
  });
}


void deepTestBiliFb() {
  group('B站长合集占位（140集不截断）', () {
    test('占位频道带 ?p=N 与时长', () {
      final c = biliPendingChannel(
        title: '二十四史',
        bvid: 'BV1xx411c7mD',
        page: const BiliPage(cid: 9, part: '史记6-10', page: 140, durationSec: 1800),
      );
      expect(c.isPending, isTrue);
      expect(c.pendingSourceUrl, contains('?p=140'));
      expect(c.durationSec, 1800);
      expect(c.name, contains('史记6-10'));
    });
    test('view 解析保留 page 与 duration', () {
      final view = parseBiliView({
        'code': 0,
        'data': {
          'title': '合集',
          'pages': [
            {'cid': 1, 'part': '一', 'page': 1, 'duration': 600},
            {'cid': 2, 'part': '二', 'page': 2, 'duration': 700},
          ],
        },
      });
      expect(view.pages[1].page, 2);
      expect(view.pages[1].durationSec, 700);
    });
  });

  group('自查其他平台', () {
    test('B站合集 ugc_season 全集可见', () {
      final view = parseBiliView({
        'code': 0,
        'data': {
          'title': '合集',
          'pages': [
            {'cid': 1, 'part': '一', 'page': 1, 'duration': 60},
          ],
          'ugc_season': {
            'sections': [
              {
                'episodes': [
                  {'cid': 11, 'title': '第1集', 'bvid': 'BVaaaaaaaaaa', 'duration': 600},
                  {'cid': 12, 'title': '第2集', 'bvid': 'BVbbbbbbbbbb', 'duration': 700},
                ],
              },
            ],
          },
        },
      });
      expect(view.pages.length, 2);
      expect(view.pages[1].bvid, 'BVbbbbbbbbbb');
      final pending = biliPendingChannel(
          title: '合集', bvid: 'BVaaaaaaaaaa', page: view.pages[1]);
      expect(pending.pendingSourceUrl, contains('BVbbbbbbbbbb'));
    });
    test('DASH manifest 是可播候选', () {
      expect(isPlayableMediaUrl('https://x.fbcdn.net/v/dash.mpd?sig=1'), isTrue);
      expect(webShareVideoKeys, contains('dash_manifest_url'));
    });
  });

  group('Facebook 预览流识别', () {
    test('og 时长提取与预览判定', () {
      const page = WebPageData(
        html: '<meta property="og:video:duration" content="600">',
        title: '',
        finalUrl: 'https://www.facebook.com/watch',
      );
      expect(extractWebShareDurationSec(page), 600);
      expect(
          isPreviewSuspect(
              expectedSec: 600, actual: const Duration(seconds: 10)),
          isTrue);
      expect(
          isPreviewSuspect(
              expectedSec: 600, actual: const Duration(seconds: 590)),
          isFalse);
      expect(
          isPreviewSuspect(
              expectedSec: 0, actual: const Duration(seconds: 10)),
          isFalse);
    });
  });
}
