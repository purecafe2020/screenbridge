import 'package:flutter/material.dart';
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

  group('深色阶梯（与 Earstash 对齐，柔和石板灰）', () {
    test('页面底 #2C2E35，panel/panel2 逐级抬亮', () {
      final dark = AppTheme.dark();
      expect(dark.scaffoldBackgroundColor, const Color(0xFF2C2E35));
      expect(dark.colorScheme.surface, const Color(0xFF363943));
      expect(dark.colorScheme.surfaceContainer, const Color(0xFF414551));
      expect(dark.colorScheme.outline, const Color(0xFF545966));
      // 阶梯单调抬亮，不回退近黑。
      expect(dark.scaffoldBackgroundColor.computeLuminance(),
          greaterThan(const Color(0xFF101012).computeLuminance()));
      expect(dark.colorScheme.surface.computeLuminance(),
          greaterThan(dark.scaffoldBackgroundColor.computeLuminance()));
    });
  });
}
