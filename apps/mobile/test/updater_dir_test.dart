import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/updater.dart';

void main() {
  group('Updater.resolveDirPath 更新包目录选择', () {
    test('没设自定义 → 用默认目录', () {
      expect(
        Updater.resolveDirPath(customPath: '', defaultPath: '/docs/updates'),
        '/docs/updates',
      );
      expect(
        Updater.resolveDirPath(customPath: '   ', defaultPath: '/docs/updates'),
        '/docs/updates',
      );
    });

    test('设了自定义 → 用自定义（两端空白被裁掉）', () {
      expect(
        Updater.resolveDirPath(
            customPath: '  D:\\Downloads\\sb  ', defaultPath: '/docs/updates'),
        'D:\\Downloads\\sb',
      );
    });
  });
}
