import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/bilibili_resolver.dart';
import 'package:screenbridge_mobile/core/douyin_resolver.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';
import 'package:screenbridge_mobile/core/wechat_channels_resolver.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

/// v0.23.1 预发布全平台路径审计（表驱动，分类 only，不联网）：
/// 每平台样本链接 → 平台识别 → 解析路由（App 内/后端优先/引导）
/// → 代表性解析后流形态 → 播放器选项。对应
/// docs/parsing-coverage.md 矩阵；真机播放仍需设备验证。
void main() {
  group('专用解析器平台（App 内直解）', () {
    test('Bilibili BV 链接识别', () {
      const url = 'https://www.bilibili.com/video/BV1xx411c7mD';
      expect(const BilibiliResolver().canHandle(url), isTrue);
      expect(extractBvid(url), 'BV1xx411c7mD');
      expect(webSharePlatformFor(url), isNull);
    });
    test('YouTube Karan 链接识别 + ID', () {
      const url = 'https://youtu.be/4pyZXbF-IYU';
      expect(const YoutubeResolver().canHandle(url), isTrue);
      expect(extractYoutubeVideoId(url), '4pyZXbF-IYU');
    });
    test('抖音 Karan 链接识别', () {
      expect(isDouyinShareUrl('https://v.douyin.com/5ZArRiWTc60/'), isTrue);
      expect(webSharePlatformFor('https://v.douyin.com/5ZArRiWTc60/'),
          isNull);
    });
    test('微信视频号 sph 链接识别', () {
      expect(
          isWechatChannelsUrl('https://weixin.qq.com/sph/AbCdEf123'),
          isTrue);
      expect(isWechatChannelsUrl('https://weixin.qq.com/other'), isFalse);
    });
  });

  group('通用分享页平台矩阵（webSharePlatformFor）', () {
    // id, 样本链接, 后端优先（日韩/国际流媒体主路走自建网关）
    const cases = <(String, String, bool)>[
      // 国外 App 内
      ('x', 'https://x.com/Khazix0918/status/2131535183144996911/video/1',
          false),
      ('instagram', 'https://www.instagram.com/reel/ABC123/', false),
      ('facebook', 'https://www.facebook.com/share/v/1J3fZhmKst/', false),
      ('facebook', 'https://fb.watch/abc123/', false),
      ('reddit', 'https://www.reddit.com/r/videos/comments/abc/x/', false),
      ('tiktok', 'https://www.tiktok.com/@user/video/123', false),
      ('threads', 'https://www.threads.net/@user/post/ABC', false),
      ('twitch', 'https://www.twitch.tv/videos/123', false),
      ('dailymotion', 'https://www.dailymotion.com/video/x123', false),
      // 日韩/国际：后端优先
      ('tver', 'https://tver.jp/episodes/ep123', true),
      ('abema', 'https://abema.tv/video/episode/123', true),
      ('nhk', 'https://www.nhk.or.jp/example', true),
      ('niconico', 'https://www.nicovideo.jp/watch/sm123', true),
      ('naver', 'https://tv.naver.com/v/123', true),
      ('kakao', 'https://tv.kakao.com/v/123', true),
      ('bstation', 'https://www.bilibili.tv/en/video/123', true),
      ('iqiyi-intl', 'https://www.iq.com/play/abc', true),
      ('wetv', 'https://wetv.vip/en/play/abc', true),
      ('viu', 'https://www.viu.com/ott/hk/zh-hk/vod/123', true),
      // 国内 App 内
      ('kuaishou', 'https://www.kuaishou.com/short-video/abc', false),
      ('weibo', 'https://weibo.com/123/AbCdEf', false),
      ('xiaohongshu', 'https://www.xiaohongshu.com/explore/abc', false),
      ('ixigua', 'https://www.ixigua.com/123', false),
      ('toutiao', 'https://www.toutiao.com/video/123/', false),
      ('pipix', 'https://h5.pipix.com/s/abc/', false),
      ('xuexi', 'https://www.xuexi.cn/example', false),
      ('yangshipin', 'https://www.yangshipin.cn/video?type=0&vid=abc',
          false),
    ];
    for (final (id, url, backendFirst) in cases) {
      test('$id 路由 backendFirst=$backendFirst', () {
        final p = webSharePlatformFor(url);
        expect(p, isNotNull, reason: url);
        expect(p!.id, id);
        expect(p.preferBackend, backendFirst);
        expect(guideOnlyPlatformFor(url), isNull);
      });
    }
    test('pipix.com 不误伤 x.com（host 精确匹配）', () {
      expect(webSharePlatformFor('https://h5.pipix.com/s/abc/')!.id,
          'pipix');
    });
  });

  group('DRM 引导名单（不认领解析）', () {
    const guide = <String>[
      'https://www.coupangplay.com/title/123',
      'https://www.tving.com/contents/123',
      'https://www.wavve.com/player/123',
      'https://www.catchplay.com/title/123',
      'https://www.netflix.com/watch/123',
    ];
    for (final url in guide) {
      test('$url 只引导', () {
        expect(guideOnlyPlatformFor(url), isNotNull);
        expect(webSharePlatformFor(url), isNull);
      });
    }
    test('Vimeo 走官方直链引导（平台解析器认领后给引导）', () {
      expect(const PlatformStreamResolver()
          .canHandle('https://vimeo.com/123456'), isTrue);
      expect(webSharePlatformFor('https://vimeo.com/123456'), isNull);
    });
    test('国内 DRM 四平台不进 App 内提取（后端/引导）', () {
      for (final url in [
        'https://v.qq.com/x/cover/abc.html',
        'https://www.iqiyi.com/v_abc.html',
        'https://v.youku.com/v_show/id_abc.html',
        'https://www.mgtv.com/b/123/456.html',
      ]) {
        expect(webSharePlatformFor(url), isNull, reason: url);
        // 在社交分享域名表内：配了自建后端才转交，未配不假装能解
        expect(looksLikeSocialShare(url), isTrue, reason: url);
      }
    });
    test('番茄/喜马拉雅闭源平台永不认领', () {
      for (final url in [
        'https://fanqienovel.com/page/123',
        'https://www.ximalaya.com/sound/123',
      ]) {
        expect(webSharePlatformFor(url), isNull, reason: url);
        expect(looksLikeSocialShare(url), isFalse, reason: url);
      }
    });
  });

  group('代表性解析后流形态 → 播放器选项', () {
    // 平台, 解析后流地址, 是否强制 hls demuxer
    const streams = <(String, String, bool)>[
      ('X twimg HLS', 'https://video.twimg.com/ext_tw_video/pl.m3u8', false),
      ('X twimg MP4', 'https://video.twimg.com/ext_tw_video/v.mp4', false),
      ('Facebook fbcdn MP4',
          'https://video-lax3-1.xx.fbcdn.net/v/t42/v.mp4', false),
      ('抖音 aweme MP4', 'https://aweme.snssdk.com/aweme/v1/play/v.mp4',
          false),
      ('YouTube HLS 清单',
          'https://manifest.googlevideo.com/api/manifest/hls/playlist/x',
          true),
      ('YouTube 合成流', 'https://rr3.googlevideo.com/videoplayback?e=1',
          false),
      ('B站 bilivideo MP4', 'https://upos-sz.bilivideo.com/v.mp4', false),
      ('视频号本机代理', 'http://127.0.0.1:18080/sph/video', false),
      ('快手 MP4', 'https://v.kuaishou.com/v.mp4', false),
      ('央视频 HLS', 'https://cdn.yangshipin.cn/live/pl.m3u8', false),
      ('TVer 后端 HLS', 'https://cdn.tver.jp/pl.m3u8', false),
    ];
    for (final (name, url, forced) in streams) {
      test(name, () {
        expect(needsForcedHlsDemuxer(url), forced);
        final demuxer = playbackDemuxerProperties(url);
        if (forced) {
          expect(demuxer['demuxer-lavf-format'], 'hls');
          expect(demuxer['reset-on-next-file'], 'demuxer-lavf-format');
        } else if (url.contains('.mp4')) {
          expect(demuxer['demuxer-lavf-format'], 'mov');
        } else {
          expect(demuxer, isEmpty);
        }
        // 网络流一律放行清单跨主机地址；绝不写空串格式
        expect(playbackPlaylistProperties(url)['load-unsafe-playlists'],
            'yes');
        expect(demuxer.values, isNot(contains('')));
      });
    }
    test('清单后播 MP4 不写空串复位（抖音/Facebook 全挂回归）', () {
      for (final url in [
        'https://aweme.snssdk.com/aweme/v1/play/v.mp4',
        'https://video-lax3-1.xx.fbcdn.net/v/t42/v.mp4',
      ]) {
        expect(
            playbackDemuxerProperties(url, previouslyForced: true)[
                'demuxer-lavf-format'],
            'mov');
      }
    });
    test('外挂音轨无扩展名清单挂载前重新强制', () {
      const audio =
          'https://manifest.googlevideo.com/api/manifest/hls/audio';
      final props = playbackDemuxerProperties(audio);
      expect(props['demuxer-lavf-format'], 'hls');
      expect(props['reset-on-next-file'], 'demuxer-lavf-format');
    });
    test('本地合并产物不放行 unsafe playlists', () {
      expect(playbackPlaylistProperties('/tmp/merged.flv')
          ['load-unsafe-playlists'], 'no');
      expect(
          playbackPlaylistProperties('file:///tmp/merged.flv')
              ['load-unsafe-playlists'],
          'no');
    });
    test('缓存目录回退：无目录关磁盘缓存不拖垮播放', () {
      expect(playbackCacheProperties(null)['cache-on-disk'], 'no');
      expect(playbackCacheProperties('')['cache-on-disk'], 'no');
      final ok = playbackCacheProperties('/support/mpv-cache');
      expect(ok['cache-on-disk'], 'yes');
      expect(ok['cache-dir'], '/support/mpv-cache');
    });
    test('代理门控：国内 CDN 直连，海外走系统代理', () {
      for (final url in [
        'https://aweme.snssdk.com/v.mp4',
        'https://upos-sz.bilivideo.com/v.mp4',
        'https://v.kuaishou.com/v.mp4',
      ]) {
        expect(
            shouldUseSystemProxy(
                url: url,
                variant: PlaybackVariant.normal,
                hasProxy: true),
            isFalse,
            reason: url);
      }
      for (final url in [
        'https://video.twimg.com/pl.m3u8',
        'https://manifest.googlevideo.com/api/manifest/hls/x',
        'https://video-lax3-1.xx.fbcdn.net/v.mp4',
      ]) {
        expect(
            shouldUseSystemProxy(
                url: url,
                variant: PlaybackVariant.normal,
                hasProxy: true),
            isTrue,
            reason: url);
      }
    });
  });
}
