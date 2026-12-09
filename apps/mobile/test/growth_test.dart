import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/growth.dart';

void main() {
  group('推广入口封存判定', () {
    test('未达封存线：入口显示', () {
      expect(Growth.isSealedCount(0), isFalse);
      expect(Growth.isSealedCount(Growth.sealStarThreshold - 1), isFalse);
    });
    test('达到/超过封存线：入口封存', () {
      expect(Growth.isSealedCount(Growth.sealStarThreshold), isTrue);
      expect(Growth.isSealedCount(Growth.sealStarThreshold + 500), isTrue);
    });
    test('推广文案带仓库地址', () {
      expect(Growth.promoText.contains(Growth.repoUrl), isTrue);
      expect(Growth.repoUrl, 'https://github.com/purecafe2020/screenbridge');
    });
  });
}
