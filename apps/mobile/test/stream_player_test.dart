import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';

void main() {
  group('isLiveDuration 直播判断', () {
    test('时长 0 或未知 → 直播', () {
      expect(isLiveDuration(Duration.zero), isTrue);
    });
    test('有时长 → 点播', () {
      expect(isLiveDuration(const Duration(minutes: 3)), isFalse);
    });
  });

  group('nextChannelIndex 频道切换', () {
    test('下一个/上一个正常移动', () {
      expect(nextChannelIndex(0, 5, 1), 1);
      expect(nextChannelIndex(3, 5, -1), 2);
    });
    test('首尾循环', () {
      expect(nextChannelIndex(4, 5, 1), 0);
      expect(nextChannelIndex(0, 5, -1), 4);
    });
    test('无频道或下标无效 → -1 不切换', () {
      expect(nextChannelIndex(0, 0, 1), -1);
      expect(nextChannelIndex(-1, 5, 1), -1);
      expect(nextChannelIndex(5, 5, 1), -1);
    });
  });

  group('formatPlaybackTime 时间格式化', () {
    test('分:秒', () {
      expect(formatPlaybackTime(Duration.zero), '0:00');
      expect(formatPlaybackTime(const Duration(seconds: 65)), '1:05');
      expect(formatPlaybackTime(const Duration(minutes: 12, seconds: 3)),
          '12:03');
    });
    test('超过一小时带小时位', () {
      expect(
          formatPlaybackTime(
              const Duration(hours: 1, minutes: 2, seconds: 3)),
          '1:02:03');
    });
    test('负数钳到 0', () {
      expect(formatPlaybackTime(const Duration(seconds: -5)), '0:00');
    });
  });
}
