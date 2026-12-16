import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/bilibili_resolver.dart';
import 'package:screenbridge_mobile/core/douyin_resolver.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/range_proxy.dart';
import 'package:screenbridge_mobile/core/resolved_stream_cache.dart';

void main() {
  group('isLiveSourceUrl 全平台直播间', () {
    test('国内：B站/抖音/快手/微博', () {
      expect(isLiveSourceUrl('https://live.bilibili.com/12345'), isTrue);
      expect(isLiveSourceUrl('https://live.douyin.com/123456'), isTrue);
      expect(isLiveSourceUrl('https://www.douyin.com/live/123'), isTrue);
      expect(isLiveSourceUrl('https://live.kuaishou.com/u/abc'), isTrue);
      expect(isLiveSourceUrl('https://www.kuaishou.com/live/abc'), isTrue);
      expect(isLiveSourceUrl('https://weibo.com/live/123'), isTrue);
    });
    test('海外：YouTube/Twitch/TikTok/X/Facebook', () {
      expect(
          isLiveSourceUrl('https://www.youtube.com/live/HfgIFGbdGJ0'), isTrue);
      expect(isLiveSourceUrl('https://www.twitch.tv/somechannel'), isTrue);
      expect(isLiveSourceUrl('https://www.tiktok.com/@abc/live'), isTrue);
      expect(isLiveSourceUrl('https://x.com/i/broadcasts/123'), isTrue);
      expect(isLiveSourceUrl('https://www.facebook.com/abc/live'), isTrue);
    });
    test('点播不误判', () {
      expect(isLiveSourceUrl('https://www.bilibili.com/video/BV1GJ411x7h7'),
          isFalse);
      expect(isLiveSourceUrl('https://www.douyin.com/video/123456'), isFalse);
      expect(isLiveSourceUrl('https://www.twitch.tv/videos/123'), isFalse);
      expect(isLiveSourceUrl('https://www.youtube.com/watch?v=abc'), isFalse);
      expect(isLiveSourceUrl('https://www.kuaishou.com/short-video/abc'),
          isFalse);
    });
  });

  group('effectiveIsLive 直链形态', () {
    test('FLV/RTMP 直链判直播，HLS 点播不单独判', () {
      expect(isLiveStreamUrl('https://cdn.example.com/live/abc.flv'), isTrue);
      expect(isLiveStreamUrl('rtmp://example.com/live/abc'), isTrue);
      expect(isLiveStreamUrl('https://cdn.example.com/vod/movie.m3u8'),
          isFalse);
      const ch = StreamChannel(
          name: 'x', url: 'https://pull.example.com/stream/abc.flv?sign=1');
      expect(ch.effectiveIsLive, isTrue);
    });
    test('播单频道标直播', () {
      final channels = parseAnyPlaylist(
          '#EXTM3U\n#EXTINF:-1,CCTV1\nhttps://example.com/cctv1.m3u8\n', '');
      expect(channels.single.effectiveIsLive, isTrue);
    });
  });

  group('range-proxy 直播排除', () {
    test('HLS 清单与非 googlevideo 直播 CDN 不走代理', () {
      expect(
          needsBoundedRangeProxy(
              'https://manifest.googlevideo.com/api/manifest/hls/x'),
          isFalse);
      expect(needsBoundedRangeProxy('https://cdn.example.com/live/x.m3u8'),
          isFalse);
      expect(needsBoundedRangeProxy('https://cdn.example.com/live/x.flv'),
          isFalse);
    });
  });

  group('B站直播', () {
    test('房间号提取', () {
      expect(extractBiliLiveRoomId('https://live.bilibili.com/6'), 6);
      expect(extractBiliLiveRoomId('https://live.bilibili.com/blanc/12345'),
          12345);
      expect(
          extractBiliLiveRoomId('https://www.bilibili.com/video/BV1GJ411x7h7'),
          isNull);
    });
    Map<String, dynamic> fixture({int liveStatus = 1}) => {
          'code': 0,
          'data': {
            'live_status': liveStatus,
            'encrypted': false,
            'playurl_info': {
              'playurl': {
                'stream': [
                  {
                    'protocol_name': 'http_stream',
                    'format': [
                      {
                        'format_name': 'flv',
                        'codec': [
                          {
                            'codec_name': 'avc',
                            'base_url': '/live-bvc/abc.flv',
                            'url_info': [
                              {'host': 'https://flv.example.com', 'extra': '?s=1'}
                            ],
                          }
                        ],
                      }
                    ],
                  },
                  {
                    'protocol_name': 'http_hls',
                    'format': [
                      {
                        'format_name': 'ts',
                        'codec': [
                          {
                            'codec_name': 'avc',
                            'base_url': '/live-bvc/abc.m3u8',
                            'url_info': [
                              {'host': 'https://hls.example.com', 'extra': '?s=2'}
                            ],
                          }
                        ],
                      }
                    ],
                  },
                ],
              },
            },
          },
        };
    test('优先 HLS，FLV 备选，标 isLive', () {
      final ch = parseBiliLiveChannels(fixture(), 6).single;
      expect(ch.url, 'https://hls.example.com/live-bvc/abc.m3u8?s=2');
      expect(ch.fallbackUrl, 'https://flv.example.com/live-bvc/abc.flv?s=1');
      expect(ch.isLive, isTrue);
      expect(ch.effectiveIsLive, isTrue);
    });
    test('未开播如实报错', () {
      expect(() => parseBiliLiveChannels(fixture(liveStatus: 0), 6),
          throwsA(anything));
    });
  });

  test('抖音直播链接被认领', () {
    expect(isDouyinShareUrl('https://live.douyin.com/123456'), isTrue);
    expect(isDouyinShareUrl('https://www.douyin.com/live/123'), isTrue);
  });

  test('直播频道缓存 TTL 封顶 5 分钟', () {
    final now = DateTime.utc(2026, 12, 16);
    final ttl = cacheTtlFor(
      const [
        StreamChannel(
            name: 'live',
            url: 'https://example.com/live/x.m3u8',
            isLive: true)
      ],
      now: now,
    );
    expect(ttl, kResolvedCacheLiveTtl);
  });
}
