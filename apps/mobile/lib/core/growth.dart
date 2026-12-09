import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// 早期推广入口（点 Star / 分享推广）的封存机制。
///
/// 定位：项目早期靠这组入口攒第一批用户与口碑，属于「阶段性工具」，
/// 不是产品的永久组成部分。GitHub Star 数达到 [sealStarThreshold]
/// 后入口自动隐藏（封存）——判定只用历史最高值，Star 偶有回落也不会
/// 让入口反复出现/消失。阈值是一行常量，调整随时可发版修改。
///
/// 数据来源与 App 既有更新检查一致（GitHub 公开 API），失败静默：
/// 拿不到就沿用本地缓存的历史最高值，绝不打扰用户。
class Growth {
  Growth._();

  static const String repoUrl = 'https://github.com/purecafe2020/screenbridge';
  static const String repoApi =
      'https://api.github.com/repos/purecafe2020/screenbridge';

  /// 封存线：Star 达到这个数，推广入口自动隐藏。
  static const int sealStarThreshold = 1000;

  static const String _cacheFile = '.sb_growth';

  /// 历史已知最高 Star 数（本地缓存，离线可用）。
  static int starsPeak = 0;

  /// 纯判定：给定的 Star 数是否已达到封存线。
  static bool isSealedCount(int stars) => stars >= sealStarThreshold;

  /// 推广入口当前是否应封存。
  static bool get sealed => isSealedCount(starsPeak);

  /// 分享推广文案（带仓库地址，对方点开就能下载/Star）。
  static String get promoText =>
      'ScreenBridge：手机直连电视/投影，零安装截图录屏；源流解析、整文件下载、一键多平台分发。开源免费，推荐给你：$repoUrl';

  static Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}$_cacheFile');
  }

  static Future<void> load() async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      final v = int.tryParse((await f.readAsString()).trim());
      if (v != null && v > starsPeak) starsPeak = v;
    } catch (_) {}
  }

  /// 拉一次仓库 Star 数并更新历史最高值；任何失败都静默。
  static Future<void> refresh() async {
    try {
      final res = await http.get(
        Uri.parse(repoApi),
        headers: {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return;
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final stars = (body['stargazers_count'] as num?)?.toInt() ?? 0;
      if (stars > starsPeak) {
        starsPeak = stars;
        final f = await _file();
        await f.writeAsString('$starsPeak');
      }
    } catch (_) {}
  }
}
