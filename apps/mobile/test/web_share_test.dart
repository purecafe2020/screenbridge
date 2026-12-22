import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';
import 'package:screenbridge_mobile/core/web_page.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';

WebPageData page(String html,
        {String finalUrl = '', String title = '', String videoSrc = ''}) =>
    WebPageData(
        html: html, finalUrl: finalUrl, title: title, videoSrc: videoSrc);

void main() {
  group('platform routing table', () {
    test('foreign platforms claim their share domains', () {
      expect(webSharePlatformFor('https://x.com/user/status/123')?.id, 'x');
      expect(webSharePlatformFor('https://twitter.com/user/status/123')?.id,
          'x');
      expect(
          webSharePlatformFor('https://www.instagram.com/reel/abc/')?.id,
          'instagram');
      expect(webSharePlatformFor('https://fb.watch/abc/')?.id, 'facebook');
      expect(webSharePlatformFor('https://www.facebook.com/watch/?v=1')?.id,
          'facebook');
      expect(webSharePlatformFor('https://www.reddit.com/r/x/comments/1/')
          ?.id, 'reddit');
      expect(webSharePlatformFor('https://v.redd.it/abc')?.id, 'reddit');
      expect(webSharePlatformFor('https://www.tiktok.com/@u/video/1')?.id,
          'tiktok');
      expect(webSharePlatformFor('https://www.threads.net/@u/post/1')?.id,
          'threads');
      expect(webSharePlatformFor('https://www.twitch.tv/videos/1')?.id,
          'twitch');
    });

    test('domestic platforms claim their share domains', () {
      expect(webSharePlatformFor('https://v.kuaishou.com/abc')?.id,
          'kuaishou');
      expect(webSharePlatformFor('https://weibo.com/123/abc')?.id, 'weibo');
      expect(webSharePlatformFor('https://www.xiaohongshu.com/explore/1')?.id,
          'xiaohongshu');
      expect(webSharePlatformFor('http://xhslink.com/abc')?.id,
          'xiaohongshu');
      expect(webSharePlatformFor('https://www.ixigua.com/123')?.id, 'ixigua');
      expect(webSharePlatformFor('https://www.toutiao.com/video/1/')?.id,
          'toutiao');
      expect(webSharePlatformFor('https://h5.pipix.com/s/abc/')?.id, 'pipix');
      expect(
          webSharePlatformFor('https://www.xuexi.cn/lgpage/detail/index.html?id=1')
              ?.id,
          'xuexi');
      expect(webSharePlatformFor('https://www.yangshipin.cn/video?type=0')
          ?.id, 'yangshipin');
    });

    test('dedicated-resolver and DRM platforms are not claimed here', () {
      expect(webSharePlatformFor('https://v.douyin.com/abc/'), isNull);
      expect(webSharePlatformFor('https://www.bilibili.com/video/BV1'), isNull);
      expect(webSharePlatformFor('https://youtu.be/abcdefghijk'), isNull);
      expect(webSharePlatformFor('https://vimeo.com/123'), isNull);
      expect(webSharePlatformFor('https://www.iqiyi.com/v_1.html'), isNull);
      expect(webSharePlatformFor('https://v.qq.com/x/cover/1.html'), isNull);
      expect(webSharePlatformFor('https://example.com/video/1'), isNull);
    });

    test('resolver order: webShare before remote backend', () {
      const all = StreamResolvers.all;
      expect(all.indexOf(StreamResolvers.webShare),
          lessThan(all.indexOf(StreamResolvers.remote)));
      expect(all.indexOf(StreamResolvers.douyin),
          lessThan(all.indexOf(StreamResolvers.webShare)));
    });
  });

  group('extraction per platform shape', () {
    test('facebook playable_url_quality_hd beats sd', () {
      final p = webSharePlatformFor('https://www.facebook.com/watch/?v=1')!;
      final v = extractWebShareVideo(
        page('{"playable_url":"https:\\/\\/scontent.fbcdn.net\\/sd.mp4",'
            '"playable_url_quality_hd":"https:\\/\\/scontent.fbcdn.net\\/hd.mp4"}'),
        p,
      );
      expect(v!.candidates.first, 'https://scontent.fbcdn.net/hd.mp4');
    });

    test('instagram video_url from embedded JSON', () {
      final p = webSharePlatformFor('https://www.instagram.com/reel/a/')!;
      final v = extractWebShareVideo(
        page('{"video_url":"https://scontent.cdninstagram.com/v/reel.mp4?x=1"}'),
        p,
      );
      expect(v!.candidates.first,
          'https://scontent.cdninstagram.com/v/reel.mp4?x=1');
    });

    test('x twimg variants: highest bitrate first', () {
      final p = webSharePlatformFor('https://x.com/u/status/1')!;
      final v = extractWebShareVideo(
        page('"variants":[{"url":"https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/632000/360.mp4"},'
            '{"url":"https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/2176000/720.mp4"}]'),
        p,
      );
      expect(v!.candidates.first, contains('2176000'));
    });

    test('reddit og:video + HLS derivation', () {
      final p = webSharePlatformFor('https://www.reddit.com/r/x/comments/1/')!;
      final v = extractWebShareVideo(
        page('<meta property="og:video" content="https://v.redd.it/abc123/DASH_720.mp4?source=fallback">'
            '<meta property="og:title" content="A clip">'),
        p,
      );
      expect(v!.candidates.first, contains('DASH_720'));
      expect(v.title, 'A clip');
      expect(deriveRedditHlsUrl(v.candidates.first),
          'https://v.redd.it/abc123/HLSPlaylist.m3u8');
      expect(deriveRedditHlsUrl('https://example.com/a.mp4'), isNull);
    });

    test('tiktok playAddr before downloadAddr', () {
      final p = webSharePlatformFor('https://www.tiktok.com/@u/video/1')!;
      final v = extractWebShareVideo(
        page('{"playAddr":"https://v16.tiktokcdn.com/play.mp4",'
            '"downloadAddr":"https://v16.tiktokcdn.com/dl.mp4"}'),
        p,
      );
      expect(v!.candidates.first, 'https://v16.tiktokcdn.com/play.mp4');
    });

    test('xiaohongshu masterUrl, kuaishou mp4Url, weibo stream_url', () {
      final xhs = webSharePlatformFor('https://www.xiaohongshu.com/explore/1')!;
      expect(
          extractWebShareVideo(
                  page('{"masterUrl":"https://sns-video.xhscdn.com/a.mp4"}'),
                  xhs)!
              .candidates
              .first,
          'https://sns-video.xhscdn.com/a.mp4');
      final ks = webSharePlatformFor('https://v.kuaishou.com/a')!;
      expect(
          extractWebShareVideo(
                  page('{"mp4Url":"https://v.kuaishou.com/a.mp4"}'), ks)!
              .candidates
              .first,
          'https://v.kuaishou.com/a.mp4');
      final wb = webSharePlatformFor('https://weibo.com/1/a')!;
      expect(
          extractWebShareVideo(
                  page('{"stream_url":"https://f.video.weibocdn.com/a.mp4"}'),
                  wb)!
              .candidates
              .first,
          'https://f.video.weibocdn.com/a.mp4');
    });

    test('xuexi/yangshipin generic m3u8 in page and video tag', () {
      final xx = webSharePlatformFor('https://www.xuexi.cn/a')!;
      final v = extractWebShareVideo(
        page('<video src="https://vod.xuexi.cn/a/index.m3u8"></video>'),
        xx,
      );
      expect(v!.candidates.first, 'https://vod.xuexi.cn/a/index.m3u8');
    });

    test('json-ld contentUrl and og:video meta', () {
      final p = webSharePlatformFor('https://www.twitch.tv/videos/1')!;
      final v = extractWebShareVideo(
        page('<script type="application/ld+json">'
            '{"@type":"VideoObject","contentUrl":"https://cdn.example.com/v.m3u8"}'
            '</script>'),
        p,
      );
      expect(v!.candidates.first, 'https://cdn.example.com/v.m3u8');
    });

    test('images and previews are never candidates', () {
      final p = webSharePlatformFor('https://x.com/u/status/1')!;
      final v = extractWebShareVideo(
        page('<meta property="og:image" content="https://pbs.twimg.com/a.jpg">'
            '"https://video.twimg.com/preview.mp4"'),
        p,
      );
      expect(v, isNull);
    });

    test('empty page extracts nothing', () {
      final p = webSharePlatformFor('https://x.com/u/status/1')!;
      expect(extractWebShareVideo(page('<html>hello</html>'), p), isNull);
    });
  });

  group('international platforms', () {
    test('JP/KR/intl domains claim, backend-first where yt-dlp strong', () {
      expect(webSharePlatformFor('https://tver.jp/episodes/ep1')?.id, 'tver');
      expect(webSharePlatformFor('https://tver.jp/episodes/ep1')?.preferBackend,
          isTrue);
      expect(webSharePlatformFor('https://abema.tv/video/episode/1')?.id,
          'abema');
      expect(webSharePlatformFor('https://www.nhk.or.jp/p/1')?.id, 'nhk');
      expect(webSharePlatformFor('https://www.nicovideo.jp/watch/sm1')?.id,
          'niconico');
      expect(webSharePlatformFor('https://tv.naver.com/v/1')?.id, 'naver');
      expect(webSharePlatformFor('https://tv.kakao.com/channel/1/cliplink/1')?.id,
          'kakao');
      expect(webSharePlatformFor('https://www.bilibili.tv/en/play/1')?.id,
          'bstation');
      expect(webSharePlatformFor('https://www.iq.com/play/1')?.id,
          'iqiyi-intl');
      expect(webSharePlatformFor('https://wetv.vip/en/play/1')?.id, 'wetv');
      expect(webSharePlatformFor('https://www.viu.com/ott/sg/en/vod/1')?.id,
          'viu');
      expect(
          webSharePlatformFor('https://www.dailymotion.com/video/x1')?.id,
          'dailymotion');
    });

    test('DRM platforms are guide-only, never claimed', () {
      for (final u in [
        'https://www.coupangplay.com/title/1',
        'https://www.tving.com/contents/1',
        'https://www.wavve.com/player/1',
        'https://www.catchplay.com/title/1',
        'https://www.netflix.com/watch/1',
      ]) {
        expect(webSharePlatformFor(u), isNull, reason: u);
        expect(guideOnlyPlatformFor(u), isNotNull, reason: u);
        expect(looksLikeSocialShare(u), isFalse, reason: u);
      }
      expect(guideOnlyPlatformFor('https://tver.jp/episodes/1'), isNull);
    });

    test('backend hints reach gateway for intl domains', () {
      for (final u in [
        'https://tver.jp/episodes/ep1',
        'https://abema.tv/video/episode/1',
        'https://www.nicovideo.jp/watch/sm1',
        'https://tv.naver.com/v/1',
        'https://tv.kakao.com/channel/1/cliplink/1',
        'https://www.bilibili.tv/en/play/1',
        'https://www.iq.com/play/1',
        'https://wetv.vip/en/play/1',
        'https://www.viu.com/ott/sg/en/vod/1',
        'https://www.dailymotion.com/video/x1',
      ]) {
        expect(looksLikeSocialShare(u), isTrue, reason: u);
      }
      // 凭据播单不外送：未知域名仍不认领
      expect(looksLikeSocialShare('https://example.com/list?token=1'),
          isFalse);
    });

    test('geo / drm classification incl JP/KR markers', () {
      expect(
          classifyWebSharePage(
              page('This video is not available in your country')),
          WebSharePageKind.geoRestricted);
      expect(classifyWebSharePage(page('お住まいの地域ではご覧いただけません')),
          WebSharePageKind.geoRestricted);
      expect(classifyWebSharePage(page('국내에서만 시청 가능합니다')),
          WebSharePageKind.geoRestricted);
      expect(classifyWebSharePage(page('Widevine DRM protected content')),
          WebSharePageKind.drm);
    });
  });

  group('classification', () {
    test('login wall / unavailable / captcha / unknown', () {
      expect(
          classifyWebSharePage(page('Log in to Instagram',
              finalUrl: 'https://www.instagram.com/accounts/login/')),
          WebSharePageKind.loginWall);
      expect(classifyWebSharePage(page('内容不存在')),
          WebSharePageKind.unavailable);
      expect(classifyWebSharePage(page('请完成滑块验证')),
          WebSharePageKind.captcha);
      expect(classifyWebSharePage(page('<html>hi</html>')),
          WebSharePageKind.unknown);
    });

    test('弱信号不串扰：页眉 Sign in / 脚本 captcha / 推荐位 unavailable', () {
      expect(
          classifyWebSharePage(
              page('<header>Sign in to continue</header><main>video</main>')),
          WebSharePageKind.unknown);
      expect(classifyWebSharePage(page('<script>captcha widevine</script>')),
          WebSharePageKind.unknown);
      expect(
          classifyWebSharePage(page('<aside>Video unavailable</aside>')),
          WebSharePageKind.unknown);
      expect(
          classifyWebSharePage(
              page('', title: 'Video unavailable - Example')),
          WebSharePageKind.unavailable);
      expect(classifyWebSharePage(page('您所在地区天气晴朗')),
          WebSharePageKind.unknown);
    });
  });

  group('backend circuit breaker', () {
    test('连接失败判定与瘦身提示', () {
      expect(isBackendConnectionFailure('连不上解析服务：ClientException'),
          isTrue);
      expect(isBackendConnectionFailure('Connection closed before header'),
          isTrue);
      expect(isBackendConnectionFailure('解析服务返回错误（HTTP 500）'),
          isFalse);
      final note = backendFailureUserNote(
          '连不上解析服务：ClientException: Connection closed, uri=http://x');
      expect(note, contains('已跳过转交'));
      expect(note, isNot(contains('ClientException')));
    });

    test('60 秒熔断、换地址与成功解除', () {
      final b = BackendCircuitBreaker();
      final t0 = DateTime(2026, 12, 22, 11);
      expect(b.isOpen('http://a', t0), isFalse);
      b.recordConnectionFailure('http://a', t0);
      expect(b.isOpen('http://a', t0.add(const Duration(seconds: 30))),
          isTrue);
      expect(b.isOpen('http://b', t0.add(const Duration(seconds: 30))),
          isFalse);
      expect(b.isOpen('http://a', t0.add(const Duration(seconds: 61))),
          isFalse);
      b.recordSuccess();
      expect(b.isOpen('http://a', t0), isFalse);
    });
  });

  group('media url helpers', () {
    test('isPlayableMediaUrl', () {
      expect(isPlayableMediaUrl('https://a.com/v.mp4?x=1'), isTrue);
      expect(isPlayableMediaUrl('https://a.com/v.m3u8'), isTrue);
      expect(isPlayableMediaUrl('https://a.com/v.jpg'), isFalse);
      expect(isPlayableMediaUrl('blob:https://a.com/1'), isFalse);
      expect(isPlayableMediaUrl('https://a.com/watch?v=1'), isFalse);
    });

    test('facebook share canonical + attempts', () {
      expect(
          facebookCanonicalFromLocation(
              'https://www.facebook.com/reel/123456/?s=share'),
          'https://www.facebook.com/reel/123456/');
      expect(
          facebookCanonicalFromLocation(
              'https://www.facebook.com/watch/?v=42&ref=share'),
          'https://www.facebook.com/watch/?v=42');
      expect(facebookCanonicalFromLocation('https://www.facebook.com/login/'),
          isNull);
      final attempts = facebookAttemptUrls(
          'https://www.facebook.com/share/v/1J3fZhmKst/',
          'https://www.facebook.com/reel/123456/');
      expect(attempts.length, 3);
      expect(attempts.first.url, contains('/reel/'));
      expect(attempts[1].url, contains('m.facebook.com'));
      expect(isPlayableMediaUrl(
          'https://video-hkg4-1.xx.fbcdn.net/v/t42.1790-2/abc'), isTrue);
    });

    test('unescapeWebUrl restores encoding only', () {
      expect(unescapeWebUrl(r'https:\/\/a.com\/v.mp4?a=1\u0026b=2'),
          'https://a.com/v.mp4?a=1&b=2');
    });
  });

  group('quality tiers', () {
    test('weibo mp4 height keys + stream_url_hd produce tiers high to low', () {
      final wb = webSharePlatformFor('https://weibo.com/1/a')!;
      final v = extractWebShareVideo(
        page('{"stream_url":"https://f.video.weibocdn.com/low.mp4",'
            '"mp4_720p_mp4":"https://f.video.weibocdn.com/mid.mp4",'
            '"mp4_1080p_mp4":"https://f.video.weibocdn.com/high.mp4"}'),
        wb,
      );
      expect(v!.tiers.map((t) => t.label), ['1080p', '720p']);
      expect(v.tiers.first.url, contains('high.mp4'));
      expect(v.candidates.first, contains('high.mp4'));
    });

    test('facebook hd/sd keys produce HD/SD tiers, hd first', () {
      final p = webSharePlatformFor('https://www.facebook.com/watch/?v=1')!;
      final v = extractWebShareVideo(
        page('{"playable_url":"https://scontent.fbcdn.net/sd.mp4",'
            '"playable_url_quality_hd":"https://scontent.fbcdn.net/hd.mp4"}'),
        p,
      );
      expect(v!.tiers.map((t) => t.label), ['HD']);
      // playable_url 无档位语义，不冒充 SD 档
    });

    test('x variants same content identity produce tiers', () {
      final p = webSharePlatformFor('https://x.com/u/status/1')!;
      final v = extractWebShareVideo(
        page(
            '"variants":[{"url":"https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/632000/360.mp4"},'
            '{"url":"https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/2176000/720.mp4"}]'),
        p,
      );
      expect(v!.tiers.map((t) => t.label), ['720p', '360p']);
    });

    test('recommended other video does not become a tier', () {
      final p = webSharePlatformFor('https://x.com/u/status/1')!;
      final v = extractWebShareVideo(
        page(
            '"https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/2176000/720.mp4" '
            '"https://video.twimg.com/ext_tw_video/999/pu/vid/avc1/5000000/1080.mp4"'),
        p,
      );
      // 1080 是另一个视频（身份不同、非明确档位键），不收
      expect(v!.tiers.map((t) => t.label), isNot(contains('1080p')));
    });

    test('rendition label objects produce tiers', () {
      final p = webSharePlatformFor('https://www.ixigua.com/123')!;
      final v = extractWebShareVideo(
        page(
            '{"renditions":[{"label":"720p","url":"https://cdn.example.com/a720.mp4"},'
            '{"label":"480p","url":"https://cdn.example.com/a480.mp4"}]}'),
        p,
      );
      expect(v!.tiers.map((t) => t.label), ['720p', '480p']);
    });

    test('single unlabeled candidate has no fake tiers', () {
      final wb = webSharePlatformFor('https://weibo.com/1/a')!;
      final v = extractWebShareVideo(
        page('{"stream_url":"https://f.video.weibocdn.com/a.mp4"}'),
        wb,
      );
      expect(v!.tiers, isEmpty);
    });

    test('reddit silent DASH heights are not tiers', () {
      final p = webSharePlatformFor('https://www.reddit.com/r/x/comments/1/')!;
      final v = extractWebShareVideo(
        page(
            '<meta property="og:video" content="https://v.redd.it/abc/DASH_720.mp4">'
            '"https://v.redd.it/abc/DASH_480.mp4"'),
        p,
      );
      expect(v!.tiers, isEmpty);
    });

    test('qualityTierForCandidate and identity helpers', () {
      expect(
          qualityTierForCandidate('https://e/v.mp4', labelHint: 'mp4_720p_mp4')
              ?.label,
          '720p');
      expect(
          qualityTierForCandidate('https://e/v.mp4', labelHint: 'stream_url_hd')
              ?.label,
          'HD');
      expect(qualityTierForCandidate('https://e/plain.mp4'), isNull);
      expect(
          webShareContentIdentity(
              'https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/632000/360.mp4'),
          webShareContentIdentity(
              'https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/2176000/720.mp4'));
    });
  });
}
