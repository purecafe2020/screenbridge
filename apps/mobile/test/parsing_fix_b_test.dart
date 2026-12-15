import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/bilibili_resolver.dart';
import 'package:screenbridge_mobile/core/douyin_resolver.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/web_page.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

// 缺陷 3/4/5 回归：YouTube 收集完整性与跨客户端备选头、
// 抖音 aweme_id 绑定、WebShare 统一评分、B 站 durl 全
// 分段 + backup_url + 多 P 部分成功。全部纯逻辑 fixture。

YoutubeStream ytMuxed({
  int height = 720,
  String client = 'ANDROID',
  String ua = 'ua-android',
  String url = 'https://rr.example.com/muxed.mp4',
  String fallbackUrl = '',
  String fallbackAudioUrl = '',
  int fallbackHeight = 0,
}) =>
    YoutubeStream(
      title: 't',
      url: url,
      qualityLabel: '${height}p',
      height: height,
      userAgent: ua,
      clientName: client,
      fallbackUrl: fallbackUrl,
      fallbackAudioUrl: fallbackAudioUrl,
      fallbackHeight: fallbackHeight,
    );

YoutubeStream ytPair({
  int height = 720,
  String client = 'VISIONOS',
  String ua = 'ua-visionos',
  String url = 'https://rr.example.com/v.mp4',
  String audioUrl = 'https://rr.example.com/a.m4a',
  String fallbackUrl = '',
  String fallbackAudioUrl = '',
  int fallbackHeight = 0,
}) =>
    YoutubeStream(
      title: 't',
      url: url,
      audioUrl: audioUrl,
      qualityLabel: '${height}p',
      height: height,
      userAgent: ua,
      clientName: client,
      fallbackUrl: fallbackUrl,
      fallbackAudioUrl: fallbackAudioUrl,
      fallbackHeight: fallbackHeight,
    );

void main() {
  group('缺陷3 YouTube 收集完整性', () {
    test('只有 ≥720p 合成流不停（缺配对继续收集）', () {
      expect(youtubeCollectionComplete([ytMuxed(height: 720)]), isFalse);
      expect(youtubeHasMuxedCandidate([ytMuxed()]), isTrue);
      expect(youtubeHasPairCandidate([ytMuxed()]), isFalse);
    });

    test('只有可下载客户端 ≥720p 配对不停（缺合成流继续收集）', () {
      expect(youtubeCollectionComplete([ytPair(height: 720)]), isFalse);
      expect(youtubeHasPairCandidate([ytPair()]), isTrue);
      expect(youtubeHasMuxedCandidate([ytPair()]), isFalse);
    });

    test('合成流 + 配对齐备才停', () {
      expect(
        youtubeCollectionComplete([ytPair(height: 720), ytMuxed(height: 360)]),
        isTrue,
      );
      expect(
        youtubeCollectionComplete([ytMuxed(height: 720), ytPair(height: 360)]),
        isTrue,
      );
    });

    test('同响应内嵌备选算齐备：合成流带配对备选单条即停', () {
      final s = ytMuxed(
        height: 720,
        fallbackUrl: 'https://rr.example.com/v.mp4',
        fallbackAudioUrl: 'https://rr.example.com/a.m4a',
        fallbackHeight: 1080,
      );
      expect(youtubeHasPairCandidate([s]), isTrue);
      expect(youtubeCollectionComplete([s]), isTrue);
    });

    test('配对带 HLS 备选不算有合成流，继续收集', () {
      final s = ytPair(
        height: 720,
        fallbackUrl: 'https://manifest.googlevideo.com/api/manifest/hls/x',
        fallbackHeight: 720,
      );
      expect(youtubeHasMuxedCandidate([s]), isFalse);
      expect(youtubeCollectionComplete([s]), isFalse);
    });

    test('HLS 清单 + 内嵌配对不算齐备（清单不是合成流）', () {
      const hls = YoutubeStream(
        title: 't',
        url: 'https://manifest.googlevideo.com/api/manifest/hls/x',
        qualityLabel: 'auto',
        height: 720,
        userAgent: 'ua-ios',
        clientName: 'IOS',
        fallbackUrl: 'https://rr.example.com/v.mp4',
        fallbackAudioUrl: 'https://rr.example.com/a.m4a',
        fallbackHeight: 720,
      );
      expect(youtubeCollectionComplete([hls]), isFalse);
    });

    test('两类齐备但都低清不过质量门槛，继续找高清', () {
      expect(
        youtubeCollectionComplete([ytMuxed(height: 360), ytPair(height: 360)]),
        isFalse,
      );
      // ANDROID 360 合成流 + ANDROID 1080 配对：配对不可下载，
      // 继续等 IOS/VISIONOS 的可下载配对
      expect(
        youtubeCollectionComplete([
          ytMuxed(height: 360),
          ytPair(
              height: 1080,
              client: 'ANDROID',
              ua: 'ua-android',
              url: 'https://rr.example.com/v2.mp4'),
        ]),
        isFalse,
      );
    });

    test('限高重解析时门槛随上限降，不必耗尽全部客户端', () {
      expect(
        youtubeCollectionComplete(
          [ytMuxed(height: 360), ytPair(height: 360)],
          maxHeight: 360,
        ),
        isTrue,
      );
    });

    test('直播 HLS（height 0）拿到即停，不为凑配对耗尽客户端', () {
      const live = YoutubeStream(
        title: 't',
        url: 'https://manifest.googlevideo.com/api/manifest/hls/live',
        qualityLabel: '直播',
        height: 0,
        userAgent: 'ua-ios',
        clientName: 'IOS',
      );
      expect(youtubeCollectionComplete([live]), isTrue);
      expect(youtubeCollectionComplete(const []), isFalse);
    });

    test('player fixture：合成流+adaptive 同响应即齐备，纯配对不齐备', () {
      final muxedPlusPair = parseYoutubePlayerResponse({
        'playabilityStatus': {'status': 'OK'},
        'videoDetails': {'title': 'x', 'isLiveContent': false},
        'streamingData': {
          'formats': [
            {
              'mimeType': 'video/mp4; codecs="avc1.64001f, mp4a.40.2"',
              'height': 720,
              'qualityLabel': '720p',
              'url': 'https://e/muxed.mp4',
            },
          ],
          'adaptiveFormats': [
            {
              'mimeType': 'video/mp4; codecs="avc1.640028"',
              'height': 1080,
              'url': 'https://e/v.mp4',
            },
            {
              'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
              'url': 'https://e/a.m4a',
            },
          ],
        },
      }, userAgent: 'ua-a', clientName: 'ANDROID');
      expect(muxedPlusPair.isMuxed, isTrue);
      expect(muxedPlusPair.fallbackHeight, 1080);
      expect(youtubeCollectionComplete([muxedPlusPair]), isTrue);

      final pairOnly = parseYoutubePlayerResponse({
        'playabilityStatus': {'status': 'OK'},
        'videoDetails': {'title': 'x', 'isLiveContent': false},
        'streamingData': {
          'adaptiveFormats': [
            {
              'mimeType': 'video/mp4; codecs="avc1.640028"',
              'height': 720,
              'url': 'https://e/v.mp4',
            },
            {
              'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
              'url': 'https://e/a.m4a',
            },
          ],
        },
      }, userAgent: 'ua-v', clientName: 'VISIONOS');
      expect(pairOnly.isPair, isTrue);
      // 旧逻辑在这里就停了；现在缺合成流必须继续收集
      expect(youtubeCollectionComplete([pairOnly]), isFalse);
    });
  });

  group('缺陷3 跨客户端备选带自己的请求头', () {
    test('selection.alternates 跨客户端备选带各自 UA，不进 fallback', () {
      final muxed = ytMuxed(height: 720); // ANDROID / ua-android
      final pair = ytPair(height: 1080); // VISIONOS / ua-visionos
      final sel = selectYoutubePlaybackCandidates([pair, muxed])!;
      expect(sel.primary, pair); // 双轨高清首选
      // 跨 UA 备选不能塞频道 fallbackUrl（无备选头字段，必 403）
      expect(sel.fallback, isNull);
      expect(sel.alternates, hasLength(1));
      final alt = sel.alternates.single;
      expect(alt.stream, muxed);
      expect(alt.clientName, 'ANDROID');
      expect(alt.headers, {'User-Agent': 'ua-android'});
      expect(alt.audioHeaders, {'User-Agent': 'ua-android'});
    });

    test('内嵌备选与跨客户端备选都在 alternates，异类优先', () {
      final muxed = ytMuxed(
        height: 720,
        fallbackUrl: 'https://rr.example.com/v-embedded.mp4',
        fallbackAudioUrl: 'https://rr.example.com/a-embedded.m4a',
        fallbackHeight: 720,
      );
      final otherMuxed = ytMuxed(
        height: 360,
        client: 'ANDROID_VR',
        ua: 'ua-vr',
        url: 'https://rr.example.com/muxed-vr.mp4',
      );
      final sel = selectYoutubePlaybackCandidates([muxed, otherMuxed])!;
      expect(sel.primary, muxed);
      // 同 UA 内嵌配对进 fallback
      expect(sel.fallback!.url, 'https://rr.example.com/v-embedded.mp4');
      expect(sel.alternates.first.stream.url,
          'https://rr.example.com/v-embedded.mp4');
      expect(sel.alternates.first.headers, {'User-Agent': 'ua-android'});
      expect(sel.alternates.last.clientName, 'ANDROID_VR');
      expect(sel.alternates.last.headers, {'User-Agent': 'ua-vr'});
    });

    test('备选缓存：按排除客户端取、过期与视频不符不取', () {
      final cache = YoutubeAlternateCache(ttl: const Duration(minutes: 30));
      final t0 = DateTime(2026, 12, 14, 12);
      cache.put(
          'videoId1234',
          [
            YoutubeAlternate(ytPair(client: 'VISIONOS', ua: 'ua-v')),
            YoutubeAlternate(ytMuxed(client: 'IOS', ua: 'ua-ios')),
          ],
          now: t0);
      expect(cache.pick('videoId1234', 'ANDROID', now: t0)!.clientName,
          'VISIONOS');
      expect(cache.pick('videoId1234', 'VISIONOS', now: t0)!.clientName, 'IOS');
      expect(
          cache.pick('videoId1234', 'VISIONOS',
              now: t0.add(const Duration(minutes: 31))),
          isNull);
      expect(cache.pick('otherVideo1', 'ANDROID', now: t0), isNull);
      cache.clear();
      expect(cache.pick('videoId1234', 'ANDROID', now: t0), isNull);
    });
  });

  group('缺陷4 抖音 aweme_id 绑定', () {
    String pageWithItems(List<Map<String, dynamic>> items) {
      final data = {
        'loaderData': {
          'video_(id)/page': {
            'videoInfoRes': {'item_list': items}
          }
        }
      };
      return '<html><script>window._ROUTER_DATA = '
          '${jsonEncode(data)};</script></html>';
    }

    Map<String, dynamic> item(String awemeId, String desc, String url) => {
          'aweme_id': awemeId,
          'desc': desc,
          'video': {
            'play_addr': {
              'url_list': [url]
            }
          },
        };

    test('推荐位作品排前面时按目标 id 取目标，不取第一个', () {
      final html = pageWithItems([
        item('7300000000000000001', '别人的视频',
            'https://cdn.example.com/other.mp4'),
        item('7300000000000000002', '目标视频',
            'https://cdn.example.com/target.mp4'),
      ]);
      final v = extractDouyinVideo(html, targetAwemeId: '7300000000000000002');
      expect(v, isNotNull);
      expect(v!.awemeId, '7300000000000000002');
      expect(v.title, '目标视频');
      expect(v.url, 'https://cdn.example.com/target.mp4');
      // 不给目标时维持旧行为取第一个
      expect(extractDouyinVideo(html)!.title, '别人的视频');
    });

    test('页面里只有别的作品时返回 null，绝不播错视频', () {
      final html = pageWithItems([
        item('7300000000000000001', '别人的视频',
            'https://cdn.example.com/other.mp4'),
      ]);
      expect(extractDouyinVideo(html, targetAwemeId: '7300000000000000002'),
          isNull);
    });

    test('数字形态 aweme_id 也绑定；id 全未知时不打死旧页面', () {
      final numeric = pageWithItems([
        {
          'aweme_id': 7300000000000000002,
          'desc': '目标',
          'video': {
            'play_addr': {
              'url_list': ['https://cdn.example.com/t.mp4']
            }
          },
        },
      ]);
      final v =
          extractDouyinVideo(numeric, targetAwemeId: '7300000000000000002');
      expect(v!.awemeId, '7300000000000000002');
      expect(v.url, 'https://cdn.example.com/t.mp4');

      final noId = pageWithItems([
        {
          'desc': '无 id 旧形态',
          'video': {
            'play_addr': {
              'url_list': ['https://cdn.example.com/legacy.mp4']
            }
          },
        },
      ]);
      expect(
          extractDouyinVideo(noId, targetAwemeId: '7300000000000000002')!.url,
          'https://cdn.example.com/legacy.mp4');
    });

    test('正则兜底只在目标 id 窗口内找，不抓前面的别的作品', () {
      const html = '{"aweme_id":"111111","video":{"play_addr":'
          '{"url_list":["https://cdn.example.com/other.mp4"]}},'
          '"aweme_id":"222222","video":{"play_addr":'
          '{"url_list":["https://cdn.example.com/target.mp4"]}}}';
      expect(extractDouyinVideo(html, targetAwemeId: '222222')!.url,
          'https://cdn.example.com/target.mp4');
      expect(extractDouyinVideo(html, targetAwemeId: '333333'), isNull);
    });

    test('douyinVideoMatchesTarget 判定', () {
      const bound = DouyinVideo(
          candidates: ['https://e/a.mp4'],
          exposedUrls: {'https://e/a.mp4'},
          awemeId: '111');
      const unbound = DouyinVideo(
          candidates: ['https://e/a.mp4'], exposedUrls: {'https://e/a.mp4'});
      expect(douyinVideoMatchesTarget(bound, '111'), isTrue);
      expect(douyinVideoMatchesTarget(bound, '222'), isFalse);
      expect(douyinVideoMatchesTarget(bound, null), isTrue);
      expect(douyinVideoMatchesTarget(unbound, '222'), isTrue);
    });
  });

  group('缺陷4 WebShare 统一评分', () {
    WebPageData page(String html) => WebPageData(html: html);

    test('单一评分：单文件压 HLS、来源档位压画质、画质分同档', () {
      // 单文件优先于 HLS，哪怕 HLS 来源档位更高
      expect(
        webShareCandidateScore('https://e/a.mp4',
            sourceRank: WebShareSourceRank.scanned),
        greaterThan(webShareCandidateScore('https://e/a.m3u8',
            sourceRank: WebShareSourceRank.jsonKey(0))),
      );
      // 高清键档位压过带 1080 数字的低清键地址
      expect(
        webShareCandidateScore('https://e/hd.mp4',
            sourceRank: WebShareSourceRank.jsonKey(0)),
        greaterThan(webShareCandidateScore('https://e/1080.mp4',
            sourceRank: WebShareSourceRank.jsonKey(2))),
      );
      // 同档按画质
      expect(
        webShareCandidateScore('https://e/1080.mp4',
            sourceRank: WebShareSourceRank.scanned),
        greaterThan(webShareCandidateScore('https://e/360.mp4',
            sourceRank: WebShareSourceRank.scanned)),
      );
    });

    test('orderWebShareCandidates 与提取共用同一评分', () {
      expect(
        orderWebShareCandidates([
          'https://e/pl.m3u8',
          'https://e/360.mp4',
          'https://e/720.mp4',
        ]),
        ['https://e/720.mp4', 'https://e/360.mp4', 'https://e/pl.m3u8'],
      );
    });

    test('提取：高清键不被带高度数字的低清地址挤掉', () {
      final p = webSharePlatformFor('https://www.facebook.com/watch/?v=1')!;
      final v = extractWebShareVideo(
        page('{"playable_url":"https://scontent.example.com/720.mp4",'
            '"playable_url_quality_hd":"https://scontent.example.com/hd.mp4"}'),
        p,
      );
      expect(v!.candidates.first, 'https://scontent.example.com/hd.mp4');
    });

    test('提取：playAddr 不被带 1080 的 downloadAddr 挤掉', () {
      final p = webSharePlatformFor('https://www.tiktok.com/@u/video/1')!;
      final v = extractWebShareVideo(
        page('{"playAddr":"https://v.example.com/play.mp4",'
            '"downloadAddr":"https://v.example.com/1080.mp4"}'),
        p,
      );
      expect(v!.candidates.first, 'https://v.example.com/play.mp4');
    });

    test('提取：JSON HLS 键与扫描 MP4 同尺，单文件在前', () {
      final p = webSharePlatformFor('https://x.com/u/status/1')!;
      final v = extractWebShareVideo(
        page('{"hls_url":"https://video.twimg.com/a/pl.m3u8"} '
            '"https://video.twimg.com/a/360.mp4"'),
        p,
      );
      expect(v!.candidates.first, 'https://video.twimg.com/a/360.mp4');
      expect(v.candidates.last, 'https://video.twimg.com/a/pl.m3u8');
    });

    test('提取：X 变体同档按码率，最高在前', () {
      final p = webSharePlatformFor('https://x.com/u/status/1')!;
      final v = extractWebShareVideo(
        page(
            '"variants":[{"url":"https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/632000/360.mp4"},'
            '{"url":"https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/2176000/720.mp4"}]'),
        p,
      );
      expect(v!.candidates.first, contains('2176000'));
    });
  });

  group('缺陷5 B站 durl 全分段 + backup_url', () {
    test('全部段按 order 排序，每段 backup 全保留', () {
      final stream = parseBiliPlayStream({
        'code': 0,
        'data': {
          'durl': [
            {
              'order': 2,
              'length': 60000,
              'size': 2000,
              'url': 'https://upos.example.com/seg2.mp4',
              'backup_url': ['https://bak.example.com/seg2.mp4'],
            },
            {
              'order': 1,
              'length': 60000,
              'size': 1000,
              'url': 'https://upos.example.com/seg1.mp4',
              'backup_url': [
                'https://bak.example.com/seg1a.mp4',
                'https://bak.example.com/seg1b.mp4',
              ],
            },
            {
              'order': 3,
              'url': 'https://upos.example.com/seg3.mp4',
              'backup_url': 'https://bak.example.com/seg3.mp4',
            },
          ],
        },
      });
      expect(stream.segments.map((s) => s.order), [1, 2, 3]);
      expect(stream.firstUrl, 'https://upos.example.com/seg1.mp4');
      expect(stream.segments[0].backupUrls, [
        'https://bak.example.com/seg1a.mp4',
        'https://bak.example.com/seg1b.mp4',
      ]);
      expect(stream.segments[0].lengthMs, 60000);
      expect(
          stream.segments[2].backupUrls, ['https://bak.example.com/seg3.mp4']);
    });

    test('段主地址缺失用 backup 顶上；全缺抛错不截断', () {
      final stream = parseBiliPlayStream({
        'code': 0,
        'data': {
          'durl': [
            {
              'order': 1,
              'url': '',
              'backup_url': [
                'https://bak.example.com/a.mp4',
                'https://bak.example.com/b.mp4',
              ],
            },
          ],
        },
      });
      expect(stream.firstUrl, 'https://bak.example.com/a.mp4');
      expect(
          stream.segments.single.backupUrls, ['https://bak.example.com/b.mp4']);

      expect(
        () => parseBiliPlayStream({
          'code': 0,
          'data': {
            'durl': [
              {'order': 1, 'url': 'https://upos.example.com/seg1.mp4'},
              {'order': 2, 'url': ''},
            ],
          },
        }),
        throwsA(isA<StreamSourceException>()),
      );
    });
  });

  group('缺陷5 B站多P部分成功', () {
    BiliPlayStream oneSeg(String url, {List<String> backups = const []}) =>
        BiliPlayStream([BiliSegment(order: 1, url: url, backupUrls: backups)]);

    test('中间一集失败跳过并注明，其余照常', () async {
      final result = await collectBiliPartChannels(
        title: '合集',
        pages: const [
          BiliPage(cid: 1, part: '第一集'),
          BiliPage(cid: 2, part: '第二集'),
          BiliPage(cid: 3, part: '第三集'),
        ],
        fetch: (page) async {
          if (page.cid == 2) {
            throw const StreamSourceException('该集需要大会员');
          }
          return oneSeg('https://upos.example.com/${page.cid}.mp4',
              backups: ['https://bak.example.com/${page.cid}.mp4']);
        },
      );
      expect(result.channels.map((c) => c.name), ['合集 · 第一集', '合集 · 第三集']);
      expect(result.skippedParts, ['第二集']);
      expect(result.note, contains('第二集'));
      expect(result.channels.first.group, contains('第二集'));
      expect(
          result.channels.first.fallbackUrl, 'https://bak.example.com/1.mp4');
      expect(result.channels.first.headers, biliPlaybackHeaders);
    });

    test('多段分集每段一个频道带段序与各自备选', () async {
      final result = await collectBiliPartChannels(
        title: '长视频',
        pages: const [BiliPage(cid: 9, part: '正片')],
        fetch: (page) async => const BiliPlayStream([
          BiliSegment(
              order: 1,
              url: 'https://upos.example.com/s1.mp4',
              backupUrls: ['https://bak.example.com/s1.mp4']),
          BiliSegment(
              order: 2,
              url: 'https://upos.example.com/s2.mp4',
              backupUrls: ['https://bak.example.com/s2.mp4']),
        ]),
      );
      expect(result.channels.map((c) => c.name), ['长视频 · 1/2', '长视频 · 2/2']);
      expect(result.channels[1].url, 'https://upos.example.com/s2.mp4');
      expect(result.channels[1].fallbackUrl, 'https://bak.example.com/s2.mp4');
      expect(result.note, isEmpty);
      expect(result.skippedParts, isEmpty);
    });

    test('全部失败才抛错且带逐集原因；超上限注明', () async {
      await expectLater(
        collectBiliPartChannels(
          title: '合集',
          pages: const [
            BiliPage(cid: 1, part: '第一集'),
            BiliPage(cid: 2, part: '第二集'),
          ],
          fetch: (page) async => throw StreamSourceException('失败${page.cid}'),
        ),
        throwsA(isA<StreamSourceException>()
            .having((e) => e.message, 'message', contains('第一集'))),
      );

      final truncated = await collectBiliPartChannels(
        title: '合集',
        pages: const [BiliPage(cid: 1, part: '第一集')],
        totalParts: 30,
        fetch: (page) async => oneSeg('https://upos.example.com/1.mp4'),
      );
      expect(truncated.note, contains('30'));
      expect(truncated.channels.single.group, contains('30'));
    });
  });
}
