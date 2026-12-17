import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/play_history.dart';

void main() {
  group('shouldSavePosition 断点值不值得记', () {
    test('直播/未知时长不记', () {
      expect(shouldSavePosition(100, 0), isFalse);
    });
    test('太靠前不记', () {
      expect(shouldSavePosition(5, 600), isFalse);
    });
    test('太靠后（片尾）不记', () {
      expect(shouldSavePosition(595, 600), isFalse);
    });
    test('中间位置记', () {
      expect(shouldSavePosition(300, 600), isTrue);
    });
  });

  group('upsertHistory 去重/置顶/上限', () {
    PlayHistoryEntry e(String url, [int pos = 0]) =>
        PlayHistoryEntry(url: url, name: url, positionSec: pos);

    test('新记录置顶', () {
      final list = upsertHistory([e('a'), e('b')], e('c'));
      expect(list.map((x) => x.url), ['c', 'a', 'b']);
    });
    test('同地址去重并更新位置', () {
      final list = upsertHistory([e('a', 10), e('b')], e('a', 99));
      expect(list.length, 2);
      expect(list.first.url, 'a');
      expect(list.first.positionSec, 99);
    });
    test('超过上限截断', () {
      var list = <PlayHistoryEntry>[];
      for (var i = 0; i < 35; i++) {
        list = upsertHistory(list, e('u$i'));
      }
      expect(list.length, 30);
      expect(list.first.url, 'u34');
    });
  });

  group('最近播放恢复列表与重解析匹配', () {
    test('sourceUrl 与频道快照 JSON 往返，旧记录兼容', () {
      const e = PlayHistoryEntry(
        url: 'https://cdn/old.mp4',
        name: '第2集',
        sourceUrl: 'https://youtu.be/abc',
        channels: [
          StreamChannel(name: '第1集', url: 'https://cdn/1.mp4'),
          StreamChannel(
              name: '第2集', url: 'https://cdn/old.mp4', qualityLabel: '1080p'),
        ],
      );
      final back = PlayHistoryEntry.fromJson(e.toJson());
      expect(back.sourceUrl, 'https://youtu.be/abc');
      expect(back.channels.length, 2);
      expect(back.channels[1].qualityLabel, '1080p');
      final old = PlayHistoryEntry.fromJson({'url': 'u', 'name': 'n'});
      expect(old.sourceUrl, '');
      expect(old.channels, isEmpty);
    });
    test('同原始链接同名去重（重解析直链变了不堆两条）', () {
      const a = PlayHistoryEntry(
          url: 'https://cdn/old', name: '第2集', sourceUrl: 'https://y/v');
      const b = PlayHistoryEntry(
          url: 'https://cdn/new', name: '第2集', sourceUrl: 'https://y/v');
      final list = upsertHistory([a], b);
      expect(list.length, 1);
      expect(list.first.url, 'https://cdn/new');
    });
    test('重解析后按名字/档位匹配回原集，不跳第一集', () {
      const channels = [
        StreamChannel(name: '第1集', url: 'https://cdn/new1'),
        StreamChannel(
            name: '第2集', url: 'https://cdn/new2-720', qualityLabel: '720p'),
        StreamChannel(
            name: '第2集', url: 'https://cdn/new2-1080', qualityLabel: '1080p'),
      ];
      expect(
          matchRestoredChannel(channels, 'https://cdn/expired', '第2集',
                  qualityLabel: '1080p')
              ?.url,
          'https://cdn/new2-1080');
      expect(matchRestoredChannel(channels, 'https://cdn/new1', 'x')?.name,
          '第1集');
      expect(matchRestoredChannel(const [], 'u', 'n'), isNull);
    });

    test('签名直链过期重解析判定与同名多集下标定位', () {
      const now = 100000000;
      const old = PlayHistoryEntry(
          url: 'https://upos-sz.bilivideo.com/a.m4s',
          name: '合集',
          sourceUrl: 'https://www.bilibili.com/video/BV1HPyczvEon',
          updatedAt: now - 31 * 60 * 1000,
          channels: [
            StreamChannel(name: '合集', url: 'https://upos-sz.bilivideo.com/1'),
            StreamChannel(
                name: '合集', url: 'https://upos-sz.bilivideo.com/a.m4s'),
          ]);
      expect(shouldReResolveRecent(old, now), isTrue);
      expect(
          shouldReResolveRecent(
              PlayHistoryEntry(
                  url: old.url,
                  name: old.name,
                  sourceUrl: old.sourceUrl,
                  updatedAt: now),
              now),
          isFalse);
      const fresh = [
        StreamChannel(name: '合集', url: 'https://cdn/new1'),
        StreamChannel(name: '合集', url: 'https://cdn/new2'),
      ];
      // 同名多集按快照下标定位第2集，不跳回第一集
      expect(matchReResolvedChannel(fresh, old)?.url, 'https://cdn/new2');
    });
  });
}