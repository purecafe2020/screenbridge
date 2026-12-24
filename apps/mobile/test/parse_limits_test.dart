import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/parse_limits.dart';

void main() {
  group('ParseDeadline', () {
    test('timeoutFor 不超总剩余与单次上限', () {
      var now = DateTime(2026, 12, 25);
      final d = ParseDeadline(const Duration(seconds: 10), now: () => now);
      expect(d.timeoutFor(const Duration(seconds: 25)),
          const Duration(seconds: 10));
      now = now.add(const Duration(seconds: 8));
      expect(d.remaining, const Duration(seconds: 2));
      expect(d.expired, isFalse);
      now = now.add(const Duration(seconds: 3));
      expect(d.expired, isTrue);
      expect(d.timeoutFor(const Duration(seconds: 1)), Duration.zero);
    });

    test('run 到期抛 TimeoutException', () async {
      final d = ParseDeadline(const Duration(milliseconds: 30));
      await expectLater(
        d.run(Future<void>.delayed(const Duration(milliseconds: 200))),
        throwsA(isA<TimeoutException>()),
      );
    });
  });

  group('readCappedBytes', () {
    test('超限抛 BodyTooLargeException，不截断冒充完整', () async {
      await expectLater(
        readCappedBytes(
            Stream.fromIterable([
              [1, 2, 3],
              [4, 5, 6],
            ]),
            maxBytes: 4),
        throwsA(isA<BodyTooLargeException>()),
      );
    });

    test('trim 只保留上限内字节', () async {
      final out = await readCappedBytes(
          Stream.fromIterable([
            [1, 2, 3],
            [4, 5, 6],
          ]),
          maxBytes: 4,
          trim: true);
      expect(out, [1, 2, 3, 4]);
    });
  });
}
