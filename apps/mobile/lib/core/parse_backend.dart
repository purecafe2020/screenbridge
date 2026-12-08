import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 解析服务后端（可选）：兼容 NFD 风格的 /parser?url= 直链解析 API。
///
/// 留空 = 引导模式：贴分享链接时只显示「怎么拿直链」的引导；
/// 配置后 = 贴分享链接自动发给该服务换直链并直接播放。
///
/// 隐私边界：配置后，用户贴的链接会发送到该后端，请只填自己信任的服务；
/// 登录态 / Cookie 永远不出本机（需要 Cookie 的内容请自建服务并在服务侧配置）。
/// 偏好存在应用私有目录，离线可用、无后端。
class ParseBackend {
  ParseBackend._();

  static String _url = '';

  static String get url => _url;
  static bool get configured => _url.isNotEmpty;

  /// 启动时加载。
  static Future<void> load() async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      _url = f.readAsStringSync().trim();
    } catch (_) {}
  }

  /// 保存；传空串 = 清除（回引导模式）。
  static Future<void> save(String url) async {
    _url = url.trim();
    try {
      final f = await _file();
      if (_url.isEmpty) {
        if (f.existsSync()) f.deleteSync();
      } else {
        await f.writeAsString(_url);
      }
    } catch (_) {}
  }

  static Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}.sb_parse_backend');
  }
}
