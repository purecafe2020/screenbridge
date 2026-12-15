import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/app_theme.dart';

void main() {
  group('全局 CJK 字体回退链', () {
    test('回退链覆盖 Windows/苹果/安卓系统字体顺序', () {
      expect(AppTheme.fontFamily, contains('Microsoft YaHei'));
      expect(AppTheme.fontFamilyFallback,
          containsAllInOrder(['PingFang SC', 'Noto Sans CJK SC']));
    });

    test('浅/深主题所有字阶与列表标题都带同一回退链', () {
      for (final theme in [AppTheme.light(), AppTheme.dark()]) {
        final styles = [
          theme.textTheme.titleMedium,
          theme.textTheme.bodyMedium,
          theme.textTheme.labelSmall,
          theme.listTileTheme.titleTextStyle,
          theme.appBarTheme.titleTextStyle,
        ];
        for (final style in styles) {
          expect(style?.fontFamily, AppTheme.fontFamily);
          expect(style?.fontFamilyFallback, AppTheme.fontFamilyFallback);
        }
      }
    });
  });
}
