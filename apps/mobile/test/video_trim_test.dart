import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/video_trim.dart';

void main() {
  group('clampTrimRange', () {
    test('keeps a valid range untouched', () {
      final r = clampTrimRange(totalMs: 60000, startMs: 5000, endMs: 30000);
      expect(r.startMs, 5000);
      expect(r.endMs, 30000);
      expect(r.durationMs(60000), 25000);
    });

    test('clamps out-of-bounds values', () {
      final r = clampTrimRange(totalMs: 60000, startMs: -100, endMs: 999999);
      expect(r.startMs, 0);
      expect(r.endMs, isNull); // 顶到结尾 = 直到结尾
    });

    test('enforces the minimum keep by extending the end', () {
      final r = clampTrimRange(totalMs: 60000, startMs: 5000, endMs: 5200);
      expect(r.durationMs(60000), 1000);
      expect(r.startMs, 5000);
    });

    test('enforces the minimum keep near the end by moving start back', () {
      final r = clampTrimRange(totalMs: 60000, startMs: 59800, endMs: 60000);
      expect(r.startMs, 59000);
      expect(r.endMs, isNull);
      expect(r.durationMs(60000), 1000);
    });

    test('degenerate totals stay safe', () {
      final r = clampTrimRange(totalMs: 0, startMs: 10, endMs: 20);
      expect(r.startMs, 0);
      expect(r.endMs, isNull);
    });
  });

  group('formatClipTime', () {
    test('formats mm:ss and h:mm:ss', () {
      expect(formatClipTime(0), '0:00');
      expect(formatClipTime(65000), '1:05');
      expect(formatClipTime(599000), '9:59');
      expect(formatClipTime(3661000), '1:01:01');
    });
  });
}
