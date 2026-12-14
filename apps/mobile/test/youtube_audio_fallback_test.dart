import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
import 'package:screenbridge_mobile/core/merged_playback.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

import 'merged_playback_test.dart' as mp;

void main() {
  group('独立音轨探测诊断 probeSeparateAudioSelection', () {
    test('HTTP 403 明确报探测阶段与状态码，不当音画合一', () async {
      final client = MockClient((_) async => http.Response('no', 403));
      final r = await probeSeparateAudioSelection(
          'https://manifest.googlevideo.com/api/manifest/hls/x',
          client: client);
      expect(r.stage, SeparateAudioProbeStage.httpError);
      expect(r.httpStatus, 403);
      expect(r.probeFailed, isTrue);
      expect(r.diagnostic, contains('403'));
      expect(r.selection, isNull);
      // 旧入口仍返回 null（兼容），诊断走新入口
      expect(
          await fetchSeparateAudioSelection('https://e/x.m3u8', client: client),
          isNull);
    });

    test('网络异常报 networkError 带摘要', () async {
      final client = MockClient((_) async => throw const SocketException('x'));
      final r =
          await probeSeparateAudioSelection('https://e/x.m3u8', client: client);
      expect(r.stage, SeparateAudioProbeStage.networkError);
      expect(r.probeFailed, isTrue);
      expect(r.diagnostic, contains('声音轨探测失败'));
    });

    test('非播单内容报 invalidPlaylist', () async {
      final client =
          MockClient((_) async => http.Response('<html>hi</html>', 200));
      final r =
          await probeSeparateAudioSelection('https://e/x.m3u8', client: client);
      expect(r.stage, SeparateAudioProbeStage.invalidPlaylist);
      expect(r.probeFailed, isTrue);
    });

    test('声明独立音频组却无 rendition 报 missingRendition', () async {
      const master = '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=5000000,AUDIO="aud"\n'
          'vid/hi.m3u8\n';
      final client = MockClient((_) async => http.Response(master, 200));
      final r = await probeSeparateAudioSelection('https://e/master.m3u8',
          client: client);
      expect(r.stage, SeparateAudioProbeStage.missingRendition);
      expect(r.probeFailed, isTrue);
      expect(r.diagnostic, contains('aud'));
      expect(r.selection!.declaredAudioGroupMissing, isTrue);
    });

    test('探到独立音轨并带备选 rendition', () async {
      const master = '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="EN",DEFAULT=YES,URI="a/en.m3u8"\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="ZH",URI="a/zh.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=5000000,AUDIO="aud"\n'
          'vid/hi.m3u8\n';
      final client = MockClient((_) async => http.Response(master, 200));
      final r = await probeSeparateAudioSelection('https://e/master.m3u8',
          client: client);
      expect(r.stage, SeparateAudioProbeStage.separateAudio);
      expect(r.probeFailed, isFalse);
      expect(r.selection!.audioUrl, 'https://e/a/en.m3u8');
      expect(r.selection!.alternateAudioUrl, 'https://e/a/zh.m3u8');
    });

    test('音画合一 master 确认 noSeparateAudio 不误报', () async {
      const master = '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000,CODECS="avc1.64001f,mp4a.40.2"\n'
          'low.m3u8\n';
      final client = MockClient((_) async => http.Response(master, 200));
      final r = await probeSeparateAudioSelection('https://e/master.m3u8',
          client: client);
      expect(r.stage, SeparateAudioProbeStage.noSeparateAudio);
      expect(r.probeFailed, isFalse);
    });

    test('最高变体音轨不可用时降档选有声变体', () {
      const master = '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud2",NAME="A",DEFAULT=YES,URI="a.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=9000000,AUDIO="aud1"\n'
          'vid/hi.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=4000000,AUDIO="aud2"\n'
          'vid/lo.m3u8\n';
      final sel = selectHlsSource(master, 'https://e/master.m3u8');
      expect(sel!.videoUrl, 'https://e/vid/lo.m3u8');
      expect(sel.audioUrl, 'https://e/a.m3u8');
      expect(sel.declaredAudioGroupMissing, isFalse);
    });
  });

  group('合并失败决策与备选链', () {
    test('retryable 矩阵：网络/5xx/空可重试，403/格式不可', () {
      expect(mergeFailureRetryable(MergeFailureStage.network, null), isTrue);
      expect(
          mergeFailureRetryable(MergeFailureStage.emptyResponse, null), isTrue);
      expect(
          mergeFailureRetryable(MergeFailureStage.downloadAudio, 503), isTrue);
      expect(
          mergeFailureRetryable(MergeFailureStage.downloadAudio, 403), isFalse);
      expect(
          mergeFailureRetryable(MergeFailureStage.mergeFormat, null), isFalse);
      expect(mergeFailureRetryable(MergeFailureStage.tooLarge, null), isFalse);
    });

    test('nextAudioMergeAction 顺序：重下声音→换格式→放弃', () {
      expect(
          nextAudioMergeAction(
              stage: MergeFailureStage.network,
              httpStatus: null,
              audioRetried: false,
              hasAlternateAudio: true,
              alternateTried: false),
          'retry-audio');
      expect(
          nextAudioMergeAction(
              stage: MergeFailureStage.downloadAudio,
              httpStatus: 403,
              audioRetried: false,
              hasAlternateAudio: true,
              alternateTried: false),
          'alternate-audio');
      expect(
          nextAudioMergeAction(
              stage: MergeFailureStage.mergeFormat,
              httpStatus: null,
              audioRetried: true,
              hasAlternateAudio: true,
              alternateTried: true),
          'give-up');
      expect(
          nextAudioMergeAction(
              stage: MergeFailureStage.downloadAudio,
              httpStatus: 403,
              audioRetried: false,
              hasAlternateAudio: false,
              alternateTried: false),
          'give-up');
    });

    test('声音 403 自动换备选声音格式合并成功', () async {
      final dir = await Directory.systemTemp.createTemp('merged-test');
      addTearDown(() => dir.delete(recursive: true));
      final bytes = mp.buildSyntheticMp4();
      var audioHits = 0;
      final client = MockClient((req) async {
        if (req.url.path == '/v.mp4') {
          return http.Response.bytes(bytes, 200);
        }
        audioHits++;
        if (req.url.path == '/a.m4a') return http.Response('no', 403);
        return http.Response.bytes(bytes, 200); // 备选 opus 地址
      });
      final path = await MergedPlayback.prepareMp4Pair(
        videoUrl: 'https://e/v.mp4',
        audioUrl: 'https://e/a.m4a',
        alternateAudioUrl: 'https://e/a.webm',
        client: client,
        cacheDirOverride: dir,
      );
      expect(File(path).existsSync(), isTrue);
      expect(audioHits, 2); // 首选 403 + 备选一次，不重下画面
    });

    test('声音 5xx 只重下声音轨一次后成功', () async {
      final dir = await Directory.systemTemp.createTemp('merged-test');
      addTearDown(() => dir.delete(recursive: true));
      final bytes = mp.buildSyntheticMp4();
      var videoHits = 0;
      var audioHits = 0;
      final client = MockClient((req) async {
        if (req.url.path == '/v.mp4') {
          videoHits++;
          return http.Response.bytes(bytes, 200);
        }
        audioHits++;
        if (audioHits == 1) return http.Response('err', 503);
        return http.Response.bytes(bytes, 200);
      });
      final path = await MergedPlayback.prepareMp4Pair(
        videoUrl: 'https://e/v.mp4',
        audioUrl: 'https://e/a.m4a',
        client: client,
        cacheDirOverride: dir,
      );
      expect(File(path).existsSync(), isTrue);
      expect(videoHits, 1);
      expect(audioHits, 2);
    });

    test('全部失败抛带阶段/HTTP 的诊断且保留首因', () async {
      final dir = await Directory.systemTemp.createTemp('merged-test');
      addTearDown(() => dir.delete(recursive: true));
      final bytes = mp.buildSyntheticMp4();
      final client = MockClient((req) async {
        if (req.url.path == '/v.mp4') {
          return http.Response.bytes(bytes, 200);
        }
        return http.Response('no', req.url.path == '/a.m4a' ? 403 : 404);
      });
      await expectLater(
        MergedPlayback.prepareMp4Pair(
          videoUrl: 'https://e/v.mp4',
          audioUrl: 'https://e/a.m4a',
          alternateAudioUrl: 'https://e/a.webm',
          client: client,
          cacheDirOverride: dir,
        ),
        throwsA(isA<MergedPlaybackException>()
            .having((e) => e.stage, 'stage', MergeFailureStage.downloadAudio)
            .having((e) => e.httpStatus, 'http', 404)
            .having((e) => e.diagnostic, 'diagnostic',
                allOf(contains('下载声音轨'), contains('404'), contains('403')))),
      );
    });

    test('googlevideo 分块 Range 下载合并（整下 403 形态避开）', () async {
      final dir = await Directory.systemTemp.createTemp('merged-test');
      addTearDown(() => dir.delete(recursive: true));
      final bytes = mp.buildSyntheticMp4();
      var rangeHits = 0;
      final client = MockClient((req) async {
        final range = req.headers['Range'];
        if (range == null) return http.Response('no', 403); // 整下被拒
        rangeHits++;
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
        final start = int.parse(m.group(1)!);
        final end = int.parse(m.group(2)!);
        final slice = bytes.sublist(
            start, end + 1 > bytes.length ? bytes.length : end + 1);
        return http.Response.bytes(slice, 206, headers: {
          'content-range':
              'bytes $start-${start + slice.length - 1}/${bytes.length}',
        });
      });
      final path = await MergedPlayback.prepareMp4Pair(
        videoUrl: 'https://rr2---sn-x.googlevideo.com/videoplayback?itag=137',
        audioUrl: 'https://rr2---sn-x.googlevideo.com/videoplayback?itag=140',
        headers: const {'User-Agent': 'ua-client'},
        client: client,
        cacheDirOverride: dir,
        chunkBytes: 64,
      );
      expect(File(path).existsSync(), isTrue);
      expect(rangeHits, greaterThan(2)); // 双轨多块
    });

    test('Range 头 403 时换 &range= 参数形态', () async {
      final dir = await Directory.systemTemp.createTemp('merged-test');
      addTearDown(() => dir.delete(recursive: true));
      final bytes = mp.buildSyntheticMp4();
      var queryHits = 0;
      final client = MockClient((req) async {
        final rangeParam = req.url.queryParameters['range'];
        if (rangeParam == null) return http.Response('no', 403);
        queryHits++;
        final parts = rangeParam.split('-');
        final start = int.parse(parts[0]);
        final end = int.parse(parts[1]);
        final slice = bytes.sublist(
            start, end + 1 > bytes.length ? bytes.length : end + 1);
        return http.Response.bytes(slice, 206, headers: {
          'content-range':
              'bytes $start-${start + slice.length - 1}/${bytes.length}',
        });
      });
      final path = await MergedPlayback.prepareMp4Pair(
        videoUrl: 'https://rr1.googlevideo.com/videoplayback?itag=137',
        audioUrl: 'https://rr1.googlevideo.com/videoplayback?itag=140',
        client: client,
        cacheDirOverride: dir,
        chunkBytes: 128,
      );
      expect(File(path).existsSync(), isTrue);
      expect(queryHits, greaterThan(0));
    });

    test('googlevideo 主机与 Range 工具纯函数', () {
      expect(isGoogleVideoHost('https://rr2---sn-a.googlevideo.com/x'), isTrue);
      expect(isGoogleVideoHost('https://manifest.googlevideo.com/x'), isTrue);
      expect(isGoogleVideoHost('https://video.twimg.com/x'), isFalse);
      expect(chunkRangeHeader(100, 50), 'bytes=100-149');
      expect(addRangeQueryParam('https://e/x?itag=140', 0, 99),
          contains('range=0-98'));
      expect(parseContentRange('bytes 0-99/1000')!.total, 1000);
      expect(parseContentRange('bytes 0-99/*')!.total, isNull);
      expect(parseContentRange(null), isNull);
    });

    test('画面下载失败阶段为 downloadVideo', () async {
      final dir = await Directory.systemTemp.createTemp('merged-test');
      addTearDown(() => dir.delete(recursive: true));
      final client = MockClient((_) async => http.Response('no', 403));
      await expectLater(
        MergedPlayback.prepareMp4Pair(
          videoUrl: 'https://e/v.mp4',
          audioUrl: 'https://e/a.m4a',
          client: client,
          cacheDirOverride: dir,
        ),
        throwsA(isA<MergedPlaybackException>()
            .having((e) => e.stage, 'stage', MergeFailureStage.downloadVideo)
            .having((e) => e.httpStatus, 'http', 403)),
      );
    });
  });

  group('YouTube 候选与备选声音格式', () {
    test('配对带备选声音格式（m4a 首选、opus 备选、避开配音轨）', () {
      final pair = selectAdaptivePair({
        'adaptiveFormats': [
          {
            'mimeType': 'video/mp4; codecs="avc1.640028"',
            'height': 1080,
            'url': 'https://e/v.mp4'
          },
          {
            'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
            'bitrate': 128000,
            'itag': 140,
            'url': 'https://e/a.m4a'
          },
          {
            'mimeType': 'audio/webm; codecs="opus"',
            'bitrate': 160000,
            'itag': 251,
            'url': 'https://e/a.webm'
          },
          {
            'mimeType': 'audio/webm; codecs="opus"',
            'bitrate': 256000,
            'url': 'https://e/dub.webm',
            'audioTrack': {'id': 'zh.1', 'isDefault': false}
          },
        ],
      }, 'x', clientName: 'VISIONOS');
      expect(pair!.audioUrl, 'https://e/a.m4a');
      expect(pair.audioFormat, 'mp4a.40.2#140');
      expect(pair.fallbackUrl, 'https://e/v.mp4');
      expect(pair.fallbackAudioUrl, 'https://e/a.webm');
      expect(pair.fallbackAudioFormat, 'opus#251');
      expect(pair.clientName, 'VISIONOS');
      expect(pair.qualityLabel, contains('mp4a.40.2#140'));
    });

    test('合成流首选时同响应配对作备选', () {
      final stream = parseYoutubePlayerResponse({
        'playabilityStatus': {'status': 'OK'},
        'videoDetails': {'title': 'x', 'isLiveContent': false},
        'streamingData': {
          'formats': [
            {
              'mimeType': 'video/mp4; codecs="avc1.64001f, mp4a.40.2"',
              'height': 720,
              'qualityLabel': '720p',
              'url': 'https://e/muxed.mp4'
            },
          ],
          'adaptiveFormats': [
            {
              'mimeType': 'video/mp4; codecs="avc1.640028"',
              'height': 1080,
              'url': 'https://e/v.mp4'
            },
            {
              'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
              'url': 'https://e/a.m4a'
            },
          ],
        },
      }, clientName: 'ANDROID');
      expect(stream.isPair, isFalse);
      expect(stream.fallbackUrl, 'https://e/v.mp4');
      expect(stream.fallbackAudioUrl, 'https://e/a.m4a');
      expect(stream.clientName, 'ANDROID');
    });

    test('候选决策：配对首选备选只取同 UA，跨客户端不塞频道', () {
      const pairA = YoutubeStream(
        title: 'x',
        url: 'https://e/v1.mp4',
        audioUrl: 'https://e/a1.m4a',
        qualityLabel: '1080p',
        height: 1080,
        userAgent: 'ua-a',
        clientName: 'VISIONOS',
        fallbackUrl: 'https://e/v1.mp4',
        fallbackAudioUrl: 'https://e/a1.webm',
      );
      const muxedB = YoutubeStream(
        title: 'x',
        url: 'https://e/muxed.mp4',
        qualityLabel: '360p',
        height: 360,
        userAgent: 'ua-b',
        clientName: 'ANDROID',
      );
      final sel = selectYoutubePlaybackCandidates([pairA, muxedB])!;
      // 高清配对压过 360p 合成流（360p 无意义，2026-12-14）
      expect(sel.primary.url, 'https://e/v1.mp4');
      // 备选取首选自带同 UA 备选声音，跨 UA 合成流不塞频道
      expect(sel.fallback!.audioUrl, 'https://e/a1.webm');

      final sel2 = selectYoutubePlaybackCandidates([pairA])!;
      expect(sel2.primary.url, 'https://e/v1.mp4');
      expect(sel2.fallback!.audioUrl, 'https://e/a1.webm');
    });

    test('逐客户端失败诊断合并相同原因', () {
      final msg = formatYoutubeClientFailures([
        (client: 'VISIONOS', message: 'HTTP 403'),
        (client: 'ANDROID', message: 'HTTP 403'),
        (client: 'IOS', message: '需要登录'),
      ]);
      expect(msg, contains('VISIONOS/ANDROID: HTTP 403'));
      expect(msg, contains('IOS: 需要登录'));
      expect(formatYoutubeClientFailures(const []), contains('没有返回'));
    });

    test('youtubeAudioFormatLabel 提取 codec 与 itag', () {
      expect(
          youtubeAudioFormatLabel(
              {'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'itag': 140}),
          'mp4a.40.2#140');
      expect(youtubeAudioFormatLabel({'mimeType': 'audio/webm'}), '');
    });
  });

  group('外挂音轨挂载诊断', () {
    test('三类失败阶段文案可区分', () {
      expect(
          formatAudioAttachDiagnostic(
              videoLoaded: false, attachRejected: false, attempts: 3),
          contains('画面轨一直没有加载'));
      expect(
          formatAudioAttachDiagnostic(
              videoLoaded: true, attachRejected: true, attempts: 3),
          contains('拒绝挂载'));
      final d = formatAudioAttachDiagnostic(
          videoLoaded: true,
          attachRejected: false,
          attempts: 3,
          mpvLog: 'error [ffmpeg] HTTP 403');
      expect(d, contains('始终没有出现'));
      expect(d, contains('403'));
    });
  });
}
