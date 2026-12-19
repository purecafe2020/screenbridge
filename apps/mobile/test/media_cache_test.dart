import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/media_cache.dart';
import 'package:screenbridge_mobile/core/play_history.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart' show StreamChannel;

void main() {
  group('media cache index', () {
    test('key prefers sourceUrl+name, falls back to url', () {
      expect(cacheKeyFor(sourceUrl: 'https://b.tv/v/1', name: '第1集', url: 'https://cdn/x'),
          'https://b.tv/v/1|第1集');
      expect(cacheKeyFor(sourceUrl: '', name: 'n', url: 'https://cdn/x'),
          'https://cdn/x');
    });

    test('upsert dedupes by key and puts newest first', () {
      const a = CacheEntry(key: 'k1', name: 'a', fileName: 'a.mp4');
      const b = CacheEntry(key: 'k2', name: 'b', fileName: 'b.mp4');
      const a2 = CacheEntry(key: 'k1', name: 'a', fileName: 'a2.mp4');
      final list = upsertCacheEntry(upsertCacheEntry([a], b), a2);
      expect(list.map((e) => e.fileName), ['a2.mp4', 'b.mp4']);
      expect(findCacheEntry(list, 'k2')?.name, 'b');
      expect(findCacheEntry(list, 'nope'), isNull);
    });

    test('entry json roundtrip', () {
      const e = CacheEntry(
          key: 'k', name: 'n', fileName: 'f.flv',
          sourceUrl: 'https://s', sizeBytes: 123, cachedAt: 456);
      final back = CacheEntry.fromJson(e.toJson());
      expect(back.key, 'k');
      expect(back.fileName, 'f.flv');
      expect(back.sizeBytes, 123);
    });
  });

  group('recent restore never plays wrong first', () {
    test('re-resolved list with no name match returns null', () {
      const fresh = [
        StreamChannel(name: '明朝那些事儿 第1集', url: 'https://cdn/m1'),
        StreamChannel(name: '明朝那些事儿 第2集', url: 'https://cdn/m2'),
      ];
      const e = PlayHistoryEntry(
        url: 'https://cdn/old3d',
        name: '2026年的3D打印已经进化到',
        sourceUrl: 'https://www.bilibili.com/video/BVwrong',
      );
      expect(matchReResolvedChannel(fresh, e), isNull);
    });

    test('re-resolved name match still定位原集', () {
      const fresh = [
        StreamChannel(name: '第1集', url: 'https://cdn/new1'),
        StreamChannel(name: '第2集', url: 'https://cdn/new2'),
      ];
      const e = PlayHistoryEntry(
          url: 'https://cdn/old2', name: '第2集', sourceUrl: 'https://s');
      expect(matchReResolvedChannel(fresh, e)?.url, 'https://cdn/new2');
    });
  });
}
