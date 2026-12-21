import 'dart:convert';
import 'dart:io';

import 'app_data.dart';

import 'smart_fill.dart';

/// 个人包装设置（无人直播的个人品牌层）：昵称、Logo、标题
/// 模板、封面卡配色与成品路径、片头播放方式。仅本地持久化。
///
/// 合规边界：包装只做「加自己的品牌」，不去除/遮挡他人水印
/// 或品牌标识；封面卡与片头片尾都是用户自己的素材。
class PackagingSettings {
  PackagingSettings({
    this.nickname = '',
    this.titleTemplate = '{nickname} 的直播间',
    this.logoPath = '',
    this.coverPath = '',
    this.bgColorValue = 0xFF101418,
    this.accentColorValue = 0xFF7BD88F,
    this.introEachLoop = false,
    this.smartFillMode = SmartFillMode.off,
    this.bgmPath = '',
    this.watermarkEnabled = false,
  });

  String nickname;
  String titleTemplate;
  String logoPath;
  String coverPath;
  int bgColorValue;
  int accentColorValue;

  /// 片头每轮都播（true）/ 仅开播时播一次（false）。
  bool introEachLoop;

  /// 竖屏智能填充模式（关闭/模糊填充/镜像填充）。图片封面
  /// 立即生效；视频推流需转码管线，当前仅作决策与提示
  /// （见 smart_fill.dart 的可行性说明）。
  SmartFillMode smartFillMode;

  /// 配乐/配音文件路径（本地 AAC .aac/.m4a；空 = 不配）。
  /// 仅铺到无声源上；源有声时混音需转码，如实跳过。
  String bgmPath;

  /// 推流时把 Logo 作水印叠右上角（需本机 ffmpeg 转码，
  /// 无 ffmpeg 如实跳过水印）。默认关，不惊扰。
  bool watermarkEnabled;

  Map<String, dynamic> toJson() => {
        'nickname': nickname,
        'titleTemplate': titleTemplate,
        'logoPath': logoPath,
        'coverPath': coverPath,
        'bgColor': bgColorValue,
        'accentColor': accentColorValue,
        'introEachLoop': introEachLoop,
        'smartFill': smartFillMode.name,
        'bgmPath': bgmPath,
        'watermarkEnabled': watermarkEnabled,
      };

  factory PackagingSettings.fromJson(Map<String, dynamic> j) =>
      PackagingSettings(
        nickname: j['nickname'] as String? ?? '',
        titleTemplate: j['titleTemplate'] as String? ?? '{nickname} 的直播间',
        logoPath: j['logoPath'] as String? ?? '',
        coverPath: j['coverPath'] as String? ?? '',
        bgColorValue: j['bgColor'] as int? ?? 0xFF101418,
        accentColorValue: j['accentColor'] as int? ?? 0xFF7BD88F,
        introEachLoop: j['introEachLoop'] as bool? ?? false,
        smartFillMode: SmartFillMode.fromName(j['smartFill'] as String?),
        bgmPath: j['bgmPath'] as String? ?? '',
        watermarkEnabled: j['watermarkEnabled'] as bool? ?? false,
      );
}

/// 标题模板渲染（纯函数）：{nickname} {date} 占位替换。
String renderTitleTemplate(
  String template, {
  required String nickname,
  DateTime? now,
}) {
  final d = now ?? DateTime.now();
  final date =
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  return template
      .replaceAll('{nickname}', nickname)
      .replaceAll('{date}', date)
      .trim();
}

class PackagingStore {
  PackagingStore._();
  static const String _file = '.sb_packaging.json';

  static Future<File> _f() async {
    final dir = await AppData.documents();
    return File('${dir.path}${Platform.pathSeparator}$_file');
  }

  static Future<PackagingSettings> load() async {
    try {
      final f = await _f();
      if (!f.existsSync()) return PackagingSettings();
      return PackagingSettings.fromJson(
          jsonDecode(f.readAsStringSync()) as Map<String, dynamic>);
    } catch (_) {
      return PackagingSettings();
    }
  }

  static Future<void> save(PackagingSettings settings) async {
    try {
      await (await _f()).writeAsString(jsonEncode(settings.toJson()));
    } catch (_) {}
  }
}
