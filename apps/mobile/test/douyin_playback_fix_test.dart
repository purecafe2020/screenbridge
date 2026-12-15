import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/douyin_resolver.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';

void main() {
  group('douyin redirect pre-resolve', () {
    test('only aweme play API needs resolve', () {
      expect(
          needsDouyinRedirectResolve(
              'https://aweme.snssdk.com/aweme/v1/play/?video_id=x&ratio=720p'),
          isTrue);
      expect(
          needsDouyinRedirectResolve(
              'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=x'),
          isTrue);
      expect(
          needsDouyinRedirectResolve(
              'https://v26-web.douyinvod.com/abc/video.mp4'),
          isFalse);
    });

    test('follows redirect with playback headers to final CDN', () async {
      final seen = <http.BaseRequest>[];
      final client = MockClient((req) async {
        seen.add(req);
        if (req.url.host == 'aweme.snssdk.com') {
          return http.Response('', 302,
              headers: {'location': 'https://v26-web.douyinvod.com/x.mp4'});
        }
        return http.Response('x', 206);
      });
      final out = await resolveDouyinPlaybackUrl(
          'https://aweme.snssdk.com/aweme/v1/play/?video_id=x',
          client: client);
      expect(out, 'https://v26-web.douyinvod.com/x.mp4');
      expect(seen.length, 2);
      for (final r in seen) {
        expect(r.headers['Referer'], 'https://www.douyin.com/');
        expect(r.headers['User-Agent'], contains('Mobile'));
        expect(r.headers['Range'], 'bytes=0-0');
      }
    });

    test('failure or non-redirect returns original', () async {
      final boom = MockClient((_) async => throw Exception('net'));
      const u = 'https://aweme.snssdk.com/aweme/v1/play/?video_id=x';
      expect(await resolveDouyinPlaybackUrl(u, client: boom), u);
      final direct = MockClient((_) async => http.Response('x', 206));
      expect(await resolveDouyinPlaybackUrl(u, client: direct), u);
      const cdn = 'https://v26-web.douyinvod.com/x.mp4';
      expect(await resolveDouyinPlaybackUrl(cdn, client: boom), cdn);
    });
  });

  group('format failure ladder capped', () {
    test('format reason wins over avformat wrapper', () {
      expect(
          classifyMpvFailure(
              'error [lavf] avformat_open_input() failed\n'
              'error [cplayer] Failed to recognize file format.'),
          MpvFailureKind.formatUnrecognized);
    });

    test('no futile force-HLS on format error', () {
      final first = nextRepairAction(MpvFailureKind.formatUnrecognized,
          tried: {}, attempts: 0);
      expect(first, RepairAction.variantRetry);
      final second = nextRepairAction(MpvFailureKind.formatUnrecognized,
          tried: {RepairAction.variantRetry}, attempts: 1);
      // 探针通播放器不通：本地中转兜底在重解析之前
      expect(second, RepairAction.rangeProxyRetry);
      final third = nextRepairAction(MpvFailureKind.formatUnrecognized,
          tried: {RepairAction.variantRetry, RepairAction.rangeProxyRetry},
          attempts: 2);
      expect(third, RepairAction.reResolve);
    });
  });
}
