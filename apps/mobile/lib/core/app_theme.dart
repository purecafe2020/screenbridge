import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'l10n.dart';

/// 主题系统：令牌来自 UI 原型（prototypes/screenbridge-ui-prototype.html）。
///
/// 中性灰阶 + 黑/白强调色，不再用绿色种子色。默认浅色（Karan：深色太压抑），
/// 用户可在设置里切 深色 / 跟随系统，选择持久化到应用目录 `.sb_theme`
/// （与 S 的语言持久化 `.sb_lang` 同一模式）。
///
/// 字阶（原型）：20 大标题 / 15 标题·正文 / 13 行标题·按钮 / 12 次要 / 11 标签。
/// 圆角：卡片 14 / 按钮 10 / 输入框 12 / chip 全圆。

class _Tokens {
  const _Tokens({
    required this.brightness,
    required this.bg,
    required this.panel,
    required this.panel2,
    required this.line,
    required this.txt,
    required this.mut,
    required this.acc,
    required this.acc2,
    required this.onAcc,
    required this.warn,
    required this.bad,
  });

  final Brightness brightness;
  final Color bg; // 页面底
  final Color panel; // 卡片 / 表面
  final Color panel2; // 内嵌块 / 输入框底
  final Color line; // 描边 / 分隔
  final Color txt; // 主文字
  final Color mut; // 次要文字
  final Color acc; // 强调（浅色=近黑，深色=近白）
  final Color acc2; // 次强调
  final Color onAcc; // 强调色上的文字
  final Color warn;
  final Color bad; // error
}

const _lightTokens = _Tokens(
  brightness: Brightness.light,
  bg: Color(0xFFF7F7F5),
  panel: Color(0xFFFFFFFF),
  panel2: Color(0xFFF1F0EC),
  line: Color(0xFFE6E4DE),
  txt: Color(0xFF1C1C1E),
  mut: Color(0xFF7A7A80),
  acc: Color(0xFF17181A),
  acc2: Color(0xFF55565B),
  onAcc: Color(0xFFFFFFFF),
  warn: Color(0xFF9A6B1F),
  bad: Color(0xFFB34A38),
);

// 深色阶梯与 Earstash 对齐。2026-12-18 真机反馈：#1E1F22 仍太黑、
// 搭配不舒服。改柔和石板灰阶梯：页面底 #2C2E35（亮度约为旧底
// 2 倍），panel/panel2/line 逐级抬亮；正文/次要文字对底对比度
// 11.7 / 7.2，过 WCAG AA。媒体区（视频/图片）仍纯黑，不在此列。
const _darkTokens = _Tokens(
  brightness: Brightness.dark,
  bg: Color(0xFF2C2E35),
  panel: Color(0xFF363943),
  panel2: Color(0xFF414551),
  line: Color(0xFF545966),
  txt: Color(0xFFECEEF3),
  mut: Color(0xFFB9BDC9),
  acc: Color(0xFFECEEF3),
  acc2: Color(0xFFC9CDD8),
  onAcc: Color(0xFF26282F),
  warn: Color(0xFFEBC98A),
  bad: Color(0xFFF0A08F),
);

class AppTheme {
  AppTheme._();

  /// 全局字体回退链：中文字形必须整串落到同一款 CJK
  /// 字体。旧主题没指定字体，拉丁字走默认字体、中文逐字
  /// 回退到系统不同字体，频道列表标题出现有的字粗有的
  /// 字细（真机 2026-12-15）。顺序按平台：Windows 微软
  /// 雅黑、macOS/iOS 苹方、Android Noto Sans CJK/SC，
  /// 都用系统自带字体，不内嵌大字体文件（包体积精简）。
  static const String fontFamily = 'Microsoft YaHei UI';
  static const List<String> fontFamilyFallback = [
    'Microsoft YaHei',
    'PingFang SC',
    'Hiragino Sans GB',
    'Noto Sans CJK SC',
    'Noto Sans SC',
    'Source Han Sans SC',
    'WenQuanYi Micro Hei',
    'sans-serif',
  ];

  // 只构建一次，语言/主题切换时不重复计算。
  static final ThemeData _light = _build(_lightTokens);
  static final ThemeData _dark = _build(_darkTokens);

  static ThemeData light() => _light;
  static ThemeData dark() => _dark;

  static ThemeData _build(_Tokens t) {
    final scheme = ColorScheme(
      brightness: t.brightness,
      primary: t.acc,
      onPrimary: t.onAcc,
      primaryContainer: t.panel2,
      onPrimaryContainer: t.txt,
      secondary: t.acc2,
      onSecondary: t.onAcc,
      secondaryContainer: t.panel2,
      onSecondaryContainer: t.txt,
      tertiary: t.warn,
      onTertiary: t.onAcc,
      tertiaryContainer: t.panel2,
      onTertiaryContainer: t.txt,
      error: t.bad,
      onError: t.onAcc,
      errorContainer: t.panel2,
      onErrorContainer: t.bad,
      surface: t.panel,
      onSurface: t.txt,
      surfaceDim: t.bg,
      surfaceBright: t.panel,
      surfaceContainerLowest: t.panel,
      surfaceContainerLow: t.panel,
      surfaceContainer: t.panel2,
      surfaceContainerHigh: t.panel2,
      surfaceContainerHighest: t.panel2,
      onSurfaceVariant: t.mut,
      outline: t.line,
      outlineVariant: t.line,
      inverseSurface: t.txt,
      onInverseSurface: t.bg,
      inversePrimary: t.acc2,
      shadow: const Color(0xFF000000),
      scrim: const Color(0xFF000000),
      surfaceTint: Colors.transparent,
    );

    TextStyle style(double size, Color color,
            {FontWeight weight = FontWeight.w400, double height = 1.45}) =>
        TextStyle(
            fontSize: size,
            color: color,
            fontWeight: weight,
            height: height,
            fontFamily: fontFamily,
            fontFamilyFallback: fontFamilyFallback);

    final textTheme = TextTheme(
      displaySmall: style(20, t.txt, weight: FontWeight.w600, height: 1.35),
      headlineSmall: style(20, t.txt, weight: FontWeight.w600, height: 1.35),
      titleLarge: style(20, t.txt, weight: FontWeight.w600, height: 1.35),
      titleMedium: style(15, t.txt, weight: FontWeight.w600, height: 1.4),
      titleSmall: style(13, t.txt, weight: FontWeight.w600, height: 1.4),
      bodyLarge: style(15, t.txt),
      bodyMedium: style(13, t.txt),
      bodySmall: style(12, t.mut),
      labelLarge: style(13, t.txt, weight: FontWeight.w600, height: 1.4),
      labelMedium: style(12, t.mut, height: 1.4),
      labelSmall: style(11, t.mut, height: 1.4),
    );

    final buttonShape =
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(10));
    const buttonPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 10);
    final buttonText = style(13, t.txt, weight: FontWeight.w600, height: 1.2);

    // 按钮文案单行：字号固定 13 + nowrap 由 ButtonStyle 的 textStyle 保证行高，
    // 溢出时按钮本身会省略，不换行撑高。
    final filledStyle = ButtonStyle(
      backgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled) ? t.panel2 : t.acc),
      foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled) ? t.mut : t.onAcc),
      textStyle: WidgetStatePropertyAll(buttonText),
      shape: WidgetStatePropertyAll(buttonShape),
      padding: const WidgetStatePropertyAll(buttonPadding),
      minimumSize: const WidgetStatePropertyAll(Size(0, 40)),
      elevation: const WidgetStatePropertyAll(0),
    );

    OutlineInputBorder inputBorder(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: color, width: width),
        );

    final isLight = t.brightness == Brightness.light;

    // Material 3 为当前 Flutter 默认（useMaterial3 已弃用，不再显式传）。
    return ThemeData(
      colorScheme: scheme,
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamilyFallback,
      textTheme: textTheme,
      scaffoldBackgroundColor: t.bg,
      canvasColor: t.bg,
      cardColor: t.panel,
      dividerColor: t.line,
      iconTheme: IconThemeData(color: t.txt, size: 20),
      appBarTheme: AppBarThemeData(
        backgroundColor: t.bg,
        foregroundColor: t.txt,
        elevation: 0,
        scrolledUnderElevation: 0,
        shadowColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        centerTitle: false,
        titleTextStyle: style(15, t.txt, weight: FontWeight.w600, height: 1.3),
        iconTheme: IconThemeData(color: t.mut, size: 20),
        actionsIconTheme: IconThemeData(color: t.mut, size: 20),
        systemOverlayStyle: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: isLight ? Brightness.dark : Brightness.light,
          statusBarBrightness: isLight ? Brightness.light : Brightness.dark,
        ),
      ),
      cardTheme: CardThemeData(
        color: t.panel,
        surfaceTintColor: Colors.transparent,
        shadowColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: t.line),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(style: filledStyle),
      elevatedButtonTheme: ElevatedButtonThemeData(style: filledStyle),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: ButtonStyle(
          foregroundColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.disabled) ? t.mut : t.txt),
          textStyle: WidgetStatePropertyAll(buttonText),
          side: WidgetStatePropertyAll(BorderSide(color: t.line)),
          shape: WidgetStatePropertyAll(buttonShape),
          padding: const WidgetStatePropertyAll(buttonPadding),
          minimumSize: const WidgetStatePropertyAll(Size(0, 40)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: ButtonStyle(
          foregroundColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.disabled) ? t.mut : t.txt),
          textStyle: WidgetStatePropertyAll(buttonText),
          shape: WidgetStatePropertyAll(buttonShape),
          padding: const WidgetStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
          minimumSize: const WidgetStatePropertyAll(Size(0, 40)),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.selected) ? t.acc : t.panel),
          foregroundColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.selected) ? t.onAcc : t.mut),
          side: WidgetStatePropertyAll(BorderSide(color: t.line)),
          textStyle: WidgetStatePropertyAll(
              style(13, t.txt, weight: FontWeight.w600, height: 1.2)),
          shape: WidgetStatePropertyAll(buttonShape),
          padding: const WidgetStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: t.panel,
        selectedColor: t.acc,
        secondarySelectedColor: t.acc,
        disabledColor: t.panel2,
        checkmarkColor: t.onAcc,
        labelStyle: style(11, t.mut, height: 1.3),
        secondaryLabelStyle: style(11, t.onAcc, height: 1.3),
        side: BorderSide(color: t.line),
        shape: const StadiumBorder(),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        iconTheme: IconThemeData(color: t.mut, size: 14),
        brightness: t.brightness,
        elevation: 0,
        pressElevation: 0,
      ),
      inputDecorationTheme: InputDecorationThemeData(
        filled: true,
        fillColor: t.panel2,
        hintStyle: style(13, t.mut),
        labelStyle: style(13, t.mut),
        floatingLabelStyle: style(12, t.txt, weight: FontWeight.w600),
        helperStyle: style(12, t.mut),
        errorStyle: style(12, t.bad),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        border: inputBorder(t.line),
        enabledBorder: inputBorder(t.line),
        focusedBorder: inputBorder(t.acc, 1.5),
        errorBorder: inputBorder(t.bad),
        focusedErrorBorder: inputBorder(t.bad, 1.5),
        disabledBorder: inputBorder(t.line),
      ),
      dividerTheme: DividerThemeData(color: t.line, thickness: 1),
      listTileTheme: ListTileThemeData(
        iconColor: t.mut,
        textColor: t.txt,
        titleTextStyle: style(13, t.txt, weight: FontWeight.w500, height: 1.4),
        subtitleTextStyle: style(12, t.mut, height: 1.4),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        minVerticalPadding: 8,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.selected) ? t.onAcc : t.mut),
        trackColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.selected) ? t.acc : t.panel2),
        trackOutlineColor: WidgetStatePropertyAll(t.line),
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.selected) ? t.acc : Colors.transparent),
        checkColor: WidgetStatePropertyAll(t.onAcc),
        side: BorderSide(color: t.line),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
      radioTheme: RadioThemeData(
        fillColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected) ? t.acc : t.mut),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: t.acc,
        linearTrackColor: t.panel2,
        circularTrackColor: t.panel2,
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: t.acc,
        inactiveTrackColor: t.panel2,
        thumbColor: t.acc,
        overlayColor: t.acc.withValues(alpha: 0.12),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: t.panel,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        titleTextStyle: style(15, t.txt, weight: FontWeight.w600, height: 1.4),
        contentTextStyle: style(13, t.txt),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: t.panel,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        dragHandleColor: t.line,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: t.txt,
        contentTextStyle: style(13, t.bg),
        actionTextColor: t.bg,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: t.panel,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: t.line),
        ),
        textStyle: style(13, t.txt),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: t.panel,
        surfaceTintColor: Colors.transparent,
        indicatorColor: t.panel2,
        labelTextStyle: WidgetStateProperty.resolveWith((states) => style(
            11, states.contains(WidgetState.selected) ? t.txt : t.mut,
            height: 1.3)),
        iconTheme: WidgetStateProperty.resolveWith((states) => IconThemeData(
            color: states.contains(WidgetState.selected) ? t.txt : t.mut,
            size: 20)),
      ),
      tabBarTheme: TabBarThemeData(
        labelColor: t.txt,
        unselectedLabelColor: t.mut,
        indicatorColor: t.acc,
        dividerColor: t.line,
        labelStyle: style(13, t.txt, weight: FontWeight.w600, height: 1.3),
        unselectedLabelStyle: style(13, t.mut, height: 1.3),
      ),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: t.acc,
        foregroundColor: t.onAcc,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: t.acc,
        selectionColor: t.acc.withValues(alpha: 0.18),
        selectionHandleColor: t.acc,
      ),
    );
  }
}

/// 外观选择：跟随系统 / 浅色 / 深色。默认浅色。
enum ThemeChoice { system, light, dark }

extension ThemeChoiceMode on ThemeChoice {
  ThemeMode get mode => switch (this) {
        ThemeChoice.system => ThemeMode.system,
        ThemeChoice.light => ThemeMode.light,
        ThemeChoice.dark => ThemeMode.dark,
      };
}

class ThemePrefs {
  ThemePrefs._();

  static ThemeChoice _choice = ThemeChoice.light;

  static ThemeChoice get choice => _choice;
  static ThemeMode get mode => _choice.mode;

  /// MaterialApp 监听它切换 themeMode。
  static final ValueNotifier<ThemeMode> modeNotifier =
      ValueNotifier<ThemeMode>(ThemeMode.light);

  /// 启动时恢复用户上次选的外观（没有记录则保持默认浅色）。
  static Future<void> load() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}.sb_theme');
      if (!f.existsSync()) return;
      final v = f.readAsStringSync().trim();
      for (final c in ThemeChoice.values) {
        if (c.name == v) {
          _choice = c;
          modeNotifier.value = c.mode;
          return;
        }
      }
    } catch (_) {}
  }

  /// 切换外观并通知重建，同时存到本地（重启后保留）。
  static void set(ThemeChoice value) {
    _choice = value;
    modeNotifier.value = value.mode;
    _persist(value);
  }

  /// 浅 <-> 深快速切换。传 [effective]（当前实际亮度，如跟随系统时）
  /// 则切到它的反面；不传则按当前 mode 判断（dark -> light，其余 -> dark）。
  static void toggle([Brightness? effective]) {
    if (effective != null) {
      set(effective == Brightness.dark ? ThemeChoice.light : ThemeChoice.dark);
    } else {
      set(mode == ThemeMode.dark ? ThemeChoice.light : ThemeChoice.dark);
    }
  }

  static Future<void> _persist(ThemeChoice value) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      await File('${dir.path}${Platform.pathSeparator}.sb_theme')
          .writeAsString(value.name);
    } catch (_) {}
  }
}

/// AppBar 上的圆形外观切换按钮（原型 .themebtn）：浅色时月亮，深色时太阳。
class ThemeToggleButton extends StatelessWidget {
  const ThemeToggleButton({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return IconButton(
      tooltip: S.tr('切换外观'),
      icon: Icon(isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined),
      iconSize: 17,
      onPressed: () => ThemePrefs.toggle(Theme.of(context).brightness),
      style: ButtonStyle(
        fixedSize: const WidgetStatePropertyAll(Size(36, 36)),
        minimumSize: const WidgetStatePropertyAll(Size(36, 36)),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        backgroundColor: WidgetStatePropertyAll(cs.surface),
        foregroundColor: WidgetStatePropertyAll(cs.onSurfaceVariant),
        side: WidgetStatePropertyAll(BorderSide(color: cs.outline)),
        shape: const WidgetStatePropertyAll(CircleBorder()),
      ),
    );
  }
}
