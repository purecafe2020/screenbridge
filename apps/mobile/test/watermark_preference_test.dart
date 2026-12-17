import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/douyin_resolver.dart';
import 'package:screenbridge_mobile/core/resolved_stream_cache.dart';
import 'package:screenbridge_mobile/core/web_page.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';

void main() {
  group('douyin watermark', () {
    test('logo_name counts as watermark and is stripped', () {
      const u =
          'https://aweme.snssdk.com/aweme/v1/play/?video_id=a&logo_name=aweme_diversion_search&ratio=720p';
      expect(isWatermarkedDouyinUrl(u), isTrue);
      expect(deriveUnwatermarkedDouyinUrl(u),
          'https://aweme.snssdk.com/aweme/v1/play/?video_id=a&ratio=720p');
      expect(
          deriveUnwatermarkedDouyinUrl(
              'https://aweme.snssdk.com/aweme/v1/playwm/?logo_name=x&video_id=a'),
          'https://aweme.snssdk.com/aweme/v1/play/?video_id=a');
    });

    test('derived clean beats exposed logo url, original kept fallback',
        () async {
      const exposed =
          'https://aweme.snssdk.com/aweme/v1/play/?video_id=a&logo_name=x';
      final video = DouyinVideo(
        candidates: orderDouyinCandidates([exposed], const []),
        exposedUrls: {exposed},
        provenUnwatermarked: true,
      );
      expect(video.candidates.first, isNot(contains('logo_name')));
      expect(await selectDouyinCandidate(video, (_) async => true),
          isNot(contains('logo_name')));
      expect(douyinFallbackCandidate(video, video.candidates.first), exposed);
    });

    test('download_no_watermark_addr collected as primary', () {
      final data = {
        'item': {
          'desc': 't',
          'video': {
            'download_addr': {
              'url_list': [
                'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=a'
              ]
            },
            'download_no_watermark_addr': {
              'url_list': ['https://cdn.example.com/clean.mp4']
            },
          }
        }
      };
      final v = extractDouyinVideo(
          '<script>window._ROUTER_DATA = ${jsonEncode(data)}</script>')!;
      expect(v.url, 'https://cdn.example.com/clean.mp4');
      expect(v.provenUnwatermarked, isTrue);
    });

    test('page-level video candidate is unproven', () {
      final v = extractDouyinVideoFromPage(const DouyinPageData(
        videoSrc: 'https://v3-dy.douyinvod.com/abc/video.mp4',
      ))!;
      expect(v.provenUnwatermarked, isFalse);
    });
  });

  group('webshare watermark preference', () {
    test('tiktok downloadAddr watermarked, playAddr first even lower', () {
      final p = webSharePlatformFor('https://www.tiktok.com/@u/video/1')!;
      final v = extractWebShareVideo(
        const WebPageData(
            html:
                '{"downloadAddr":"https://v.example.com/1080.mp4","playAddr":"https://v.example.com/play.mp4"}'),
        p,
      )!;
      expect(v.candidates.first, 'https://v.example.com/play.mp4');
      expect(v.watermarkedUrls, {'https://v.example.com/1080.mp4'});
    });

    test('kuaishou mainMvUrls escaped json beats mp4Url', () {
      final p = webSharePlatformFor('https://v.kuaishou.com/a')!;
      final v = extractWebShareVideo(
        const WebPageData(
            html:
                r'{\"mp4Url\":\"https://v.example.com/wm.mp4\",\"mainMvUrls\":[{\"url\":\"https://v.example.com/clean.mp4\"}]}'),
        p,
      )!;
      expect(v.candidates.first, 'https://v.example.com/clean.mp4');
    });

    test('xiaohongshu originVideoKey beats masterUrl', () {
      final p = webSharePlatformFor('https://www.xiaohongshu.com/explore/1')!;
      final v = extractWebShareVideo(
        const WebPageData(
            html:
                '{"masterUrl":"https://sns-video.xhscdn.com/a.mp4","consumer":{"originVideoKey":"origin/key1"}}'),
        p,
      )!;
      expect(v.candidates.first, 'https://sns-video-bd.xhscdn.com/origin/key1');
      expect(v.candidates, contains('https://sns-video.xhscdn.com/a.mp4'));
    });

    test('logo_name url ranked below unknown clean url', () {
      final p = webSharePlatformFor('https://www.tiktok.com/@u/video/1')!;
      final v = extractWebShareVideo(
        const WebPageData(
            html:
                '"https://v.example.com/a.mp4?logo_name=x" "https://v.example.com/b.mp4"'),
        p,
      )!;
      expect(v.candidates.first, 'https://v.example.com/b.mp4');
      expect(v.watermarkedUrls,
          contains('https://v.example.com/a.mp4?logo_name=x'));
    });
  });

  test('cache watermark marker detection', () {
    expect(hasWatermarkMarker('https://x/playwm/?a=1'), isTrue);
    expect(hasWatermarkMarker('https://x/play/?logo_name=y'), isTrue);
    expect(hasWatermarkMarker('https://x/clean.mp4'), isFalse);
  });
}
