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

  /// 地址归一化：用户常只填 IP:端口（如 192.168.0.1:8090），
  /// 无协议头时 Uri.parse 会当相对路径、HttpClient 直接抛异常，
  /// 探活与解析都会误判失败。无协议自动补 http://（局域网自建场景）。
  static String normalize(String raw) {
    final v = raw.trim();
    if (v.isEmpty) return v;
    if (v.contains('://')) return v;
    return 'http://$v';
  }

  /// 启动时加载。
  static Future<void> load() async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      _url = normalize(f.readAsStringSync());
    } catch (_) {}
  }

  /// 健康检查地址：网关根路径无主页，/health 才是探活端点。
  /// 用户填的地址可能带尾斜杠，统一收口避免双斜杠。
  static String healthUrl(String base) {
    var b = base.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return '$b/health';
  }

  /// 探活：GET /health 返回 200 视为在线。未配置直接返回 false；
  /// 超时/连不上如实返回 false，不假装已连接。
  static Future<bool> checkHealth({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (!configured) return false;
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.getUrl(Uri.parse(healthUrl(_url))).timeout(timeout);
      final resp = await req.close().timeout(timeout);
      await resp.drain<void>();
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 保存；传空串 = 清除（回引导模式）。
  static Future<void> save(String url) async {
    _url = normalize(url);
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
