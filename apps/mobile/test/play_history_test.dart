import 'package:flutter_test/flutter_test.dart';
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
}
