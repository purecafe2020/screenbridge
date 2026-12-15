import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/resolved_stream_cache.dart';

void main() {
  // 固定基准时刻：2026-12-15T00:00:00Z
  final t0 = DateTime.fromMillisecondsSinceEpoch(1797292800000, isUtc: true);
  int epochSec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;

  group('normalizeCacheKey 规范化', () {
    test('scheme/host 小写、去 fragment、去默认端口、路径保留大小写', () {
      expect(
        normalizeCacheKey('HTTPS://Example.COM:443/Watch/ABC#t=10'),
        'https://example.com/Watch/ABC',
      );
      expect(
          normalizeCacheKey('http://example.com:80/a'), 'http://example.com/a');
      expect(normalizeCacheKey('https://example.com:8443/a'),
          'https://example.com:8443/a');
      expect(normalizeCacheKey('https://example.com'), 'https://example.com/');
    });

    test('跟踪参数去掉、有意义参数保留并排序（顺序无关）', () {
      const a =
          'https://example.com/v?id=42&utm_source=x&fbclid=f&gclid=g&spm=s&utm_medium=m';
      expect(normalizeCacheKey(a), 'https://example.com/v?id=42');
      expect(
        normalizeCacheKey('https://example.com/v?b=2&a=1&a=0'),
        normalizeCacheKey('https://example.com/v?a=0&b=2&a=1'),
      );
      expect(normalizeCacheKey('https://example.com/v?token=abc'),
          'https://example.com/v?token=abc');
    });

    test('YouTube 各种形态统一成视频 ID', () {
      const id = 'dQw4w9WgXcQ';
      for (final url in [
        'https://www.youtube.com/watch?v=$id',
        'https://www.youtube.com/watch?v=$id&list=PLx&t=30&si=share',
        'https://m.youtube.com/watch?v=$id',
        'https://music.youtube.com/watch?v=$id',
        'https://youtu.be/$id?si=share',
        'https://www.youtube.com/shorts/$id',
        'https://www.youtube.com/live/$id?feature=share',
        'https://www.youtube.com/embed/$id',
        'https://www.youtube-nocookie.com/embed/$id',
      ]) {
        expect(normalizeCacheKey(url), 'youtube:$id', reason: url);
      }
    });

    test('非 YouTube 站点的 ?v= 不冒充、YouTube 无视频 ID 走通用规范化', () {
      expect(normalizeCacheKey('https://example.com/watch?v=dQw4w9WgXcQ'),
          'https://example.com/watch?v=dQw4w9WgXcQ');
      expect(normalizeCacheKey('https://youtube.com/playlist?list=PLx'),
          'https://youtube.com/playlist?list=PLx');
    });

    test('不可缓存输入返回空串', () {
      for (final url in [
        '',
        '   ',
        'not a url',
        '#EXTM3U\n#EXTINF:-1,频道\nhttp://example.com/a.m3u8',
        'dQw4w9WgXcQ', // 裸 ID 不当链接
        'file:///tmp/a.m3u8',
        'magnet:?xt=urn:btih:abc',
      ]) {
        expect(normalizeCacheKey(url), '', reason: url);
      }
      expect(normalizeCacheKey('rtmp://Example.com/live/1'),
          'rtmp://example.com/live/1');
    });
  });

  group('streamExpiryOf 过期时刻提取', () {
    StreamChannel ch(String url,
            {String audio = '', String fallback = '', String fbAudio = ''}) =>
        StreamChannel(
          name: 'c',
          url: url,
          audioUrl: audio,
          fallbackUrl: fallback,
          fallbackAudioUrl: fbAudio,
        );

    test('expire 秒 / expires 毫秒 / exp / deadline 都认', () {
      final at = t0.add(const Duration(hours: 2));
      expect(
          streamExpiryOf(
              [ch('https://cdn.example.com/a?expire=${epochSec(at)}')]),
          at);
      expect(
          streamExpiryOf([
            ch('https://cdn.example.com/a?expires=${at.millisecondsSinceEpoch}')
          ]),
          at);
      expect(
          streamExpiryOf([ch('https://cdn.example.com/a?exp=${epochSec(at)}')]),
          at);
      expect(
          streamExpiryOf(
              [ch('https://cdn.example.com/a?deadline=${epochSec(at)}')]),
          at);
      expect(
          streamExpiryOf(
              [ch('https://cdn.example.com/a?EXPIRE=${epochSec(at)}')]),
          at);
    });

    test('主址/声音轨/备选/备选声音轨取最早', () {
      final early = t0.add(const Duration(minutes: 30));
      final late = t0.add(const Duration(hours: 5));
      final expiry = streamExpiryOf([
        ch('https://cdn.example.com/v?expire=${epochSec(late)}',
            audio: 'https://cdn.example.com/a?expire=${epochSec(late)}',
            fallback: 'https://cdn.example.com/f?expire=${epochSec(late)}',
            fbAudio: 'https://cdn.example.com/fa?expire=${epochSec(early)}'),
        ch('https://cdn.example.com/other?expire=${epochSec(late)}'),
      ]);
      expect(expiry, early);
    });

    test('无过期信息或值不像 epoch 时返回 null', () {
      expect(streamExpiryOf([ch('https://cdn.example.com/a?token=x')]), isNull);
      expect(streamExpiryOf([ch('https://cdn.example.com/a?expires=3600')]),
          isNull); // 相对秒数不误判
      expect(streamExpiryOf([ch('https://cdn.example.com/a?expire=soon')]),
          isNull);
      expect(streamExpiryOf([ch('')]), isNull);
      expect(streamExpiryOf(const []), isNull);
    });
  });

  group('cacheTtlFor TTL 策略', () {
    StreamChannel expiringIn(Duration d) => StreamChannel(
          name: 'c',
          url: 'https://cdn.example.com/a?expire=${epochSec(t0.add(d))}',
        );

    test('跟随直链过期：减 60 秒安全余量', () {
      expect(cacheTtlFor([expiringIn(const Duration(hours: 2))], now: t0),
          const Duration(hours: 2) - kResolvedCacheExpirySafety);
    });

    test('上限 6 小时', () {
      expect(cacheTtlFor([expiringIn(const Duration(days: 30))], now: t0),
          kResolvedCacheMaxTtl);
    });

    test('已过期或只剩安全余量内：不缓存', () {
      expect(cacheTtlFor([expiringIn(const Duration(minutes: -5))], now: t0),
          isNull);
      expect(cacheTtlFor([expiringIn(const Duration(seconds: 30))], now: t0),
          isNull);
      expect(cacheTtlFor([expiringIn(kResolvedCacheExpirySafety)], now: t0),
          isNull);
    });

    test('无过期信息：单条 30 分钟、播单 10 分钟、空列表不缓存', () {
      const single = [StreamChannel(name: 'c', url: 'https://x.example.com/a')];
      expect(cacheTtlFor(single, now: t0), kResolvedCacheDefaultTtl);
      final playlist = List.generate(kResolvedCachePlaylistThreshold,
          (i) => StreamChannel(name: 'c$i', url: 'https://x.example.com/$i'));
      expect(cacheTtlFor(playlist, now: t0), kResolvedCachePlaylistTtl);
      final few = playlist.take(kResolvedCachePlaylistThreshold - 1).toList();
      expect(cacheTtlFor(few, now: t0), kResolvedCacheDefaultTtl);
      expect(cacheTtlFor(const [], now: t0), isNull);
    });

    test('播单带过期信息时跟随过期而非播单默认值', () {
      final playlist = List.generate(
          20,
          (i) => StreamChannel(
              name: 'c$i',
              url:
                  'https://x.example.com/$i?expire=${epochSec(t0.add(const Duration(hours: 3)))}'));
      expect(cacheTtlFor(playlist, now: t0),
          const Duration(hours: 3) - kResolvedCacheExpirySafety);
    });
  });

  group('ResolvedStreamCache 行为', () {
    late Directory dir;
    late DateTime now;
    late ResolvedStreamCache cache;

    ResolvedStreamCache newCache({int? maxEntries, int? maxBytes}) =>
        ResolvedStreamCache(
          clock: () => now,
          directoryProvider: () async => dir,
          maxEntries: maxEntries ?? kResolvedCacheMaxEntries,
          maxBytes: maxBytes ?? kResolvedCacheMaxBytes,
        );

    CachedResolvedStream result(String url, {String name = '频道'}) =>
        CachedResolvedStream(
          channels: [StreamChannel(name: name, url: url)],
          sourceUrl: url,
        );

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('sb_cache_test_');
      now = t0;
      cache = newCache();
    });

    tearDown(() async {
      await dir.delete(recursive: true);
    });

    test('put/get 往返保留频道全部字段', () async {
      const channel = StreamChannel(
        name: '主视频',
        url: 'https://cdn.example.com/v.mp4',
        group: '分组',
        logo: 'https://cdn.example.com/logo.png',
        tvgId: 'id1',
        headers: {'Referer': 'https://example.com/'},
        audioUrl: 'https://cdn.example.com/a.m4a',
        audioHeaders: {'User-Agent': 'UA'},
        fallbackUrl: 'https://cdn.example.com/f.mp4',
        fallbackAudioUrl: 'https://cdn.example.com/fa.m4a',
      );
      await cache.put(
          'https://example.com/watch/1',
          const CachedResolvedStream(
              channels: [channel], sourceUrl: 'https://example.com/watch/1'));
      final hit = await cache.get('https://example.com/watch/1');
      expect(hit, isNotNull);
      expect(hit!.sourceUrl, 'https://example.com/watch/1');
      final c = hit.channels.single;
      expect(c.name, '主视频');
      expect(c.url, channel.url);
      expect(c.group, '分组');
      expect(c.logo, channel.logo);
      expect(c.tvgId, 'id1');
      expect(c.headers, {'Referer': 'https://example.com/'});
      expect(c.audioUrl, channel.audioUrl);
      expect(c.audioHeaders, {'User-Agent': 'UA'});
      expect(c.fallbackUrl, channel.fallbackUrl);
      expect(c.fallbackAudioUrl, channel.fallbackAudioUrl);
    });

    test('未命中与不可缓存链接返回 null', () async {
      expect(await cache.get('https://example.com/none'), isNull);
      await cache.put('#EXTM3U\n...', result('https://cdn.example.com/a'));
      expect(await cache.entryCount(), 0);
      expect(await cache.get('#EXTM3U'), isNull);
    });

    test('规范化键命中：跟踪参数/fragment/YouTube 形态差异不影响', () async {
      await cache.put('https://example.com/v?id=1&utm_source=x',
          result('https://cdn.example.com/a.mp4'));
      expect(await cache.get('https://EXAMPLE.com/v?id=1#frag'), isNotNull);
      expect(await cache.get('https://example.com/v?id=2'), isNull);

      await cache.put('https://www.youtube.com/watch?v=dQw4w9WgXcQ&si=share',
          result('https://cdn.example.com/yt.mp4'));
      expect(await cache.get('https://youtu.be/dQw4w9WgXcQ?t=9'), isNotNull);
      expect(await cache.get('https://www.youtube.com/shorts/dQw4w9WgXcQ'),
          isNotNull);
    });

    test('默认 TTL 到期后未命中并移除；播单 TTL 更短', () async {
      await cache.put(
          'https://example.com/one', result('https://cdn.example.com/a'));
      final playlist = CachedResolvedStream(
        channels: List.generate(
            20,
            (i) =>
                StreamChannel(name: 'c$i', url: 'https://cdn.example.com/$i')),
        sourceUrl: 'https://example.com/list.m3u',
      );
      await cache.put('https://example.com/list.m3u', playlist);

      now = t0.add(const Duration(minutes: 9));
      expect(await cache.get('https://example.com/list.m3u'), isNotNull);
      now = t0.add(const Duration(minutes: 11));
      expect(await cache.get('https://example.com/list.m3u'), isNull);
      expect(await cache.get('https://example.com/one'), isNotNull);
      now = t0.add(const Duration(minutes: 31));
      expect(await cache.get('https://example.com/one'), isNull);
      // 默认 TTL 到期不删除：stale 宽限内保留作重解析失败兜底
      expect((await cache.lookup('https://example.com/one'))!.freshness,
          CacheFreshness.stale);
      expect(await cache.entryCount(), 2);
      now = t0.add(const Duration(hours: 25));
      expect(await cache.lookup('https://example.com/one'), isNull);
      expect(await cache.entryCount(), 0);
    });

    test('直链过期感知：到期前安全余量起未命中；已过期结果不缓存', () async {
      final expire = t0.add(const Duration(hours: 1));
      await cache.put('https://example.com/signed',
          result('https://cdn.example.com/a?expire=${epochSec(expire)}'));
      now = expire.subtract(const Duration(seconds: 61));
      expect(await cache.get('https://example.com/signed'), isNotNull);
      now = expire.subtract(const Duration(seconds: 59));
      expect(await cache.get('https://example.com/signed'), isNull);

      now = t0;
      await cache.put(
          'https://example.com/dead',
          result(
              'https://cdn.example.com/a?expire=${epochSec(t0.subtract(const Duration(minutes: 1)))}'));
      expect(await cache.get('https://example.com/dead'), isNull);
      expect(await cache.entryCount(), 0);
    });

    test('占位频道（url 空）按源地址签名过期', () async {
      final expire = t0.add(const Duration(minutes: 20));
      final source =
          'https://cdn.example.com/live.m3u8?expire=${epochSec(expire)}';
      await cache.put(
          source,
          CachedResolvedStream(
            channels: const [StreamChannel(name: '主视频', url: '')],
            sourceUrl: source,
          ));
      now = t0.add(const Duration(minutes: 10));
      expect(await cache.get(source), isNotNull);
      now = t0.add(const Duration(minutes: 20));
      expect(await cache.get(source), isNull);
    });

    test('跨重启持久化：新实例同目录命中', () async {
      await cache.put(
          'https://example.com/one', result('https://cdn.example.com/a'));
      final restarted = newCache();
      final hit = await restarted.get('https://example.com/one');
      expect(hit?.channels.single.url, 'https://cdn.example.com/a');
    });

    test('损坏文件容忍：按空缓存且可被新 put 覆盖', () async {
      final file = File('${dir.path}/${ResolvedStreamCache.fileName}');
      await file.writeAsString('{{{not json');
      expect(await cache.get('https://example.com/one'), isNull);
      await cache.put(
          'https://example.com/one', result('https://cdn.example.com/a'));
      expect(await newCache().get('https://example.com/one'), isNotNull);

      // 形状不对的 JSON 同样容忍
      await file.writeAsString(jsonEncode({'entries': 'oops'}));
      expect(await newCache().get('https://example.com/one'), isNull);
    });

    test('部分条目损坏只跳过坏条目', () async {
      await cache.put(
          'https://example.com/good', result('https://cdn.example.com/a'));
      final file = File('${dir.path}/${ResolvedStreamCache.fileName}');
      final decoded = jsonDecode(await file.readAsString()) as Map;
      (decoded['entries'] as List).add({'key': 42, 'channels': 'x'});
      (decoded['entries'] as List).add({
        'key': 'https://example.com/expired',
        'expiresAt': t0.millisecondsSinceEpoch - 1000,
        'hardExpiry': true,
        'channels': [
          {'name': 'c', 'url': 'https://cdn.example.com/old'}
        ],
      });
      await file.writeAsString(jsonEncode(decoded));
      final restarted = newCache();
      expect(await restarted.get('https://example.com/good'), isNotNull);
      expect(await restarted.get('https://example.com/expired'), isNull);
      expect(await restarted.entryCount(), 1);
    });

    test('凭据头剥掉且不落盘，防盗链头保留', () async {
      await cache.put(
        'https://example.com/one',
        const CachedResolvedStream(channels: [
          StreamChannel(
            name: 'c',
            url: 'https://cdn.example.com/a',
            headers: {
              'Cookie': 'session=SECRET1',
              'set-cookie': 'x=SECRET2',
              'AUTHORIZATION': 'Bearer SECRET3',
              'Proxy-Authorization': 'Basic SECRET4',
              'Referer': 'https://example.com/',
            },
            audioUrl: 'https://cdn.example.com/audio',
            audioHeaders: {'cookie': 'session=SECRET5', 'User-Agent': 'UA'},
          ),
        ]),
      );
      final hit = await cache.get('https://example.com/one');
      expect(hit!.channels.single.headers, {'Referer': 'https://example.com/'});
      expect(hit.channels.single.audioHeaders, {'User-Agent': 'UA'});
      final onDisk = await File('${dir.path}/${ResolvedStreamCache.fileName}')
          .readAsString();
      for (final secret in [
        'SECRET1',
        'SECRET2',
        'SECRET3',
        'SECRET4',
        'SECRET5'
      ]) {
        expect(onDisk.contains(secret), isFalse, reason: secret);
      }
    });

    test('返回的频道/头表不可变，调用方改原表不影响缓存', () async {
      final headers = {'Referer': 'https://example.com/'};
      await cache.put(
        'https://example.com/one',
        CachedResolvedStream(channels: [
          StreamChannel(
              name: 'c', url: 'https://cdn.example.com/a', headers: headers),
        ]),
      );
      headers['Referer'] = 'https://evil.example.com/';
      final hit = await cache.get('https://example.com/one');
      expect(hit!.channels.single.headers['Referer'], 'https://example.com/');
      expect(
          () => hit.channels.single.headers['X'] = 'y', throwsUnsupportedError);
      expect(
          () => hit.channels.add(hit.channels.single), throwsUnsupportedError);
    });

    test('LRU 条数上限：get 刷新新近度，最久未用先淘汰', () async {
      final small = newCache(maxEntries: 3);
      for (var i = 0; i < 3; i++) {
        await small.put(
            'https://example.com/$i', result('https://cdn.example.com/$i'));
      }
      // 摸一下 0，淘汰顺序变为 1,2,0
      expect(await small.get('https://example.com/0'), isNotNull);
      await small.put(
          'https://example.com/3', result('https://cdn.example.com/3'));
      expect(await small.entryCount(), 3);
      expect(await small.get('https://example.com/1'), isNull);
      expect(await small.get('https://example.com/0'), isNotNull);
      expect(await small.get('https://example.com/3'), isNotNull);
    });

    test('默认上限 50 条', () async {
      for (var i = 0; i < kResolvedCacheMaxEntries + 5; i++) {
        await cache.put(
            'https://example.com/$i', result('https://cdn.example.com/$i'));
      }
      expect(await cache.entryCount(), kResolvedCacheMaxEntries);
      expect(await cache.get('https://example.com/0'), isNull);
      expect(
          await cache
              .get('https://example.com/${kResolvedCacheMaxEntries + 4}'),
          isNotNull);
    });

    test('字节上限：超限淘汰 LRU，落盘文件不超限；单条超大不缓存', () async {
      final small = newCache(maxBytes: 1200);
      for (var i = 0; i < 6; i++) {
        await small.put(
          'https://example.com/$i',
          CachedResolvedStream(channels: [
            StreamChannel(
                name: '频道$i-${'x' * 80}', url: 'https://cdn.example.com/$i'),
          ]),
        );
      }
      final file = File('${dir.path}/${ResolvedStreamCache.fileName}');
      expect(await file.length(), lessThanOrEqualTo(1200));
      expect(await small.get('https://example.com/5'), isNotNull);
      expect(await small.get('https://example.com/0'), isNull);

      await small.put(
        'https://example.com/huge',
        CachedResolvedStream(channels: [
          StreamChannel(name: 'y' * 5000, url: 'https://cdn.example.com/h'),
        ]),
      );
      expect(await small.get('https://example.com/huge'), isNull);
      expect(await file.length(), lessThanOrEqualTo(1200));
    });

    test('put 替换同键；不可缓存的新结果不毁新鲜旧条目', () async {
      await cache.put('https://example.com/one',
          result('https://cdn.example.com/old', name: '旧'));
      await cache.put('https://example.com/one',
          result('https://cdn.example.com/new', name: '新'));
      expect(await cache.entryCount(), 1);
      final replaced = await cache.get('https://example.com/one');
      expect(replaced!.channels.single.name, '新');
      // alternates 合并：旧主址降为备选保留
      expect(replaced.channels.single.fallbackUrl,
          'https://cdn.example.com/old');

      // 新结果已过期/为空 → 新鲜旧条目保留（一次坏解析不毁好缓存）
      await cache.put(
          'https://example.com/one',
          result(
              'https://cdn.example.com/a?expire=${epochSec(t0.subtract(const Duration(minutes: 1)))}'));
      expect((await cache.get('https://example.com/one'))!.channels.single.name,
          '新');
      await cache.put(
          'https://example.com/one', const CachedResolvedStream(channels: []));
      expect(await cache.get('https://example.com/one'), isNotNull);
    });

    test('proven 好条目不被更差新解析降级，新主址补为备选', () async {
      await cache.put(
          'https://example.com/v',
          const CachedResolvedStream(channels: [
            StreamChannel(
                name: '1080p 合流',
                url: 'https://cdn.example.com/hd',
                audioUrl: 'https://cdn.example.com/hd.m4a'),
          ]));
      await cache.markProven('https://example.com/v');
      await cache.put(
          'https://example.com/v',
          const CachedResolvedStream(channels: [
            StreamChannel(name: '360p', url: 'https://cdn.example.com/sd'),
          ]));
      final hit = await cache.get('https://example.com/v');
      expect(hit!.channels.single.url, 'https://cdn.example.com/hd');
      expect(hit.channels.single.fallbackUrl, 'https://cdn.example.com/sd');
      expect((await cache.lookup('https://example.com/v'))!.proven, isTrue);
    });

    test('瞬时播放错误不失效；直链已死未证明失效、proven 容忍一次', () async {
      await cache.put(
          'https://example.com/a', result('https://cdn.example.com/a'));
      await cache.notePlaybackFailure('https://example.com/a',
          streamDead: false);
      expect(await cache.get('https://example.com/a'), isNotNull);
      await cache.notePlaybackFailure('https://example.com/a',
          streamDead: true);
      expect(await cache.get('https://example.com/a'), isNull);

      await cache.put(
          'https://example.com/b', result('https://cdn.example.com/b'));
      await cache.markProven('https://example.com/b');
      await cache.notePlaybackFailure('https://example.com/b',
          streamDead: true);
      expect(await cache.get('https://example.com/b'), isNotNull);
      await cache.notePlaybackFailure('https://example.com/b',
          streamDead: true);
      expect(await cache.get('https://example.com/b'), isNull);
    });

    test('markProven 续期默认 TTL；签名过期不续', () async {
      await cache.put(
          'https://example.com/a', result('https://cdn.example.com/a'));
      now = t0.add(const Duration(minutes: 25));
      await cache.markProven('https://example.com/a');
      now = t0.add(const Duration(minutes: 40));
      expect(await cache.get('https://example.com/a'), isNotNull);

      final expire = t0.add(const Duration(hours: 1));
      await cache.put('https://example.com/s',
          result('https://cdn.example.com/s?expire=${epochSec(expire)}'));
      await cache.markProven('https://example.com/s');
      now = expire;
      expect(await cache.lookup('https://example.com/s'), isNull);
    });

    test('nearExpiry 新鲜度；dedupe 并发同链接只解析一次', () async {
      await cache.put(
          'https://example.com/a', result('https://cdn.example.com/a'));
      expect((await cache.lookup('https://example.com/a'))!.freshness,
          CacheFreshness.fresh);
      now = t0.add(const Duration(minutes: 25));
      expect((await cache.lookup('https://example.com/a'))!.freshness,
          CacheFreshness.nearExpiry);

      var calls = 0;
      Future<int> loader() async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return calls;
      }

      final results = await Future.wait([
        cache.dedupe('https://example.com/x?utm_source=1', loader),
        cache.dedupe('https://EXAMPLE.com/x', loader),
      ]);
      expect(calls, 1);
      expect(results, [1, 1]);
      // 完成后可再次解析
      expect(await cache.dedupe('https://example.com/x', loader), 2);
    });

    test('键归一化：www/X status/B站 p=1/分享参数/尾斜杠', () {
      expect(normalizeCacheKey('https://www.bilibili.com/video/BV1xx/?p=1&vd_source=ab'),
          normalizeCacheKey('https://bilibili.com/video/BV1xx'));
      expect(normalizeCacheKey('https://x.com/user/status/123/video/1?s=20&t=abc'),
          normalizeCacheKey('https://x.com/user/status/123'));
      expect(normalizeCacheKey('https://www.bilibili.com/video/BV1xx?p=2'),
          isNot(normalizeCacheKey('https://bilibili.com/video/BV1xx')));
    });

    test('isStreamDeadError 只认 403/404/410', () {
      expect(isStreamDeadError('HTTP 403 Forbidden'), isTrue);
      expect(isStreamDeadError('404 Not Found'), isTrue);
      expect(isStreamDeadError('HandshakeException terminated'), isFalse);
      expect(isStreamDeadError('Error decoding audio'), isFalse);
      expect(isStreamDeadError('Connection timed out'), isFalse);
    });

    test('invalidate 与 clear', () async {
      await cache.put(
          'https://example.com/one', result('https://cdn.example.com/a'));
      await cache.put(
          'https://example.com/two', result('https://cdn.example.com/b'));
      await cache.invalidate('https://EXAMPLE.com/one?utm_source=x');
      expect(await cache.get('https://example.com/one'), isNull);
      expect(await cache.get('https://example.com/two'), isNotNull);

      await cache.clear();
      expect(await cache.entryCount(), 0);
      expect(await cache.get('https://example.com/two'), isNull);
      expect(await File('${dir.path}/${ResolvedStreamCache.fileName}').exists(),
          isFalse);
      expect(await newCache().get('https://example.com/two'), isNull);
    });

    test('并发 put 不丢条目；落盘无临时文件残留', () async {
      await Future.wait([
        for (var i = 0; i < 20; i++)
          cache.put(
              'https://example.com/$i', result('https://cdn.example.com/$i')),
      ]);
      expect(await cache.entryCount(), 20);
      final leftovers =
          await dir.list().where((e) => e.path.contains('.tmp.')).toList();
      expect(leftovers, isEmpty);
    });
  });
}
