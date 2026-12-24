import 'dart:convert';
import 'dart:io';

import 'parse_backend.dart';
import 'web_login_ua.dart';

/// 自建零门槛（2026-12-15）：配对码一键配置解析服务 +
/// App 内登录取 Cookie 发到用户自己的网关。
///
/// 合规边界：只登录用户自己的账号；Cookie 只发往用户
/// 自己配置的网关地址，绝不发往任何第三方；发送前必须
/// 用户显式确认（UI 层同意弹窗，本层 consent 参数兜底）。

/// 配对载荷：网关 /pair/start 生成的一次性 token + 地址。
/// 形态：screenbridge://pair?url=<gateway>&token=<token>
/// （可做成二维码内容，也可粘贴）。
class PairingPayload {
  const PairingPayload({required this.gatewayUrl, required this.token});
  final String gatewayUrl;
  final String token;

  static PairingPayload? parse(String raw) {
    final text = raw.trim();
    // JSON 形态 {"url": "...", "token": "..."}
    if (text.startsWith('{')) {
      try {
        final m = jsonDecode(text) as Map<String, dynamic>;
        final url = '${m['url'] ?? ''}'.trim();
        final token = '${m['token'] ?? ''}'.trim();
        if (url.isEmpty || token.isEmpty) return null;
        return PairingPayload(
            gatewayUrl: ParseBackend.normalize(url), token: token);
      } catch (_) {
        return null;
      }
    }
    final uri = Uri.tryParse(text);
    if (uri == null) return null;
    final url = uri.queryParameters['url'] ?? uri.queryParameters['gateway'] ?? '';
    final token = uri.queryParameters['token'] ?? '';
    if (url.isEmpty || token.isEmpty) return null;
    return PairingPayload(
        gatewayUrl: ParseBackend.normalize(url), token: token);
  }
}

/// 可 App 内登录取 Cookie 的平台（用户自己的账号）。
class CookieLoginTarget {
  const CookieLoginTarget(this.name, this.loginUrl, this.cookieDomain,
      {this.userAgent = cookieLoginMobileUa});
  final String name;
  final String loginUrl;
  final String cookieDomain;

  /// Android 登录页 UA：国内平台移动 Chrome（短信/扫码
  /// 登录形态）；X/Instagram 用 Firefox UA（沿用已有登录
  /// 页形态）。X/Instagram 均可用自有账号密码登录，保留；
  /// 页面里的 Google 登录按钮在 App 内会被 Google 拦截，
  /// 同意弹窗已注明不要用（见 web_login_ua.dart）。
  final String userAgent;
}

const cookieLoginTargets = <CookieLoginTarget>[
  CookieLoginTarget('抖音', 'https://www.douyin.com/', '.douyin.com'),
  CookieLoginTarget('Bilibili', 'https://www.bilibili.com/', '.bilibili.com'),
  CookieLoginTarget('微博', 'https://weibo.com/', '.weibo.com'),
  CookieLoginTarget('小红书', 'https://www.xiaohongshu.com/', '.xiaohongshu.com'),
  CookieLoginTarget('X', 'https://x.com/', '.x.com',
      userAgent: androidWebLoginUa),
  CookieLoginTarget('Instagram', 'https://www.instagram.com/', '.instagram.com',
      userAgent: androidWebLoginUa),
];

/// WebView CookieManager 返回的 "name=value; name2=value2"
/// 转 Netscape cookies.txt 格式（yt-dlp 可读）。
/// 纯函数，可单测。空值/无等号的碎片丢弃。
String cookiesToNetscape(String cookieHeader, String domain,
    {DateTime? now}) {
  final expiry =
      ((now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000) +
          365 * 24 * 3600;
  final b = StringBuffer('# Netscape HTTP Cookie File\n');
  for (final part in cookieHeader.split(';')) {
    final kv = part.trim();
    final eq = kv.indexOf('=');
    if (eq <= 0) continue;
    final name = kv.substring(0, eq).trim();
    final value = kv.substring(eq + 1).trim();
    if (name.isEmpty || value.isEmpty) continue;
    b.writeln('$domain\tTRUE\t/\tFALSE\t$expiry\t$name\t$value');
  }
  return b.toString();
}

int countNetscapeCookies(String netscape) => netscape
    .split('\n')
    .where((l) => l.trim().isNotEmpty && !l.startsWith('#'))
    .length;

/// 网关配对/Cookie 上传客户端。只连用户自己的网关。
class SelfHostClient {
  SelfHostClient({HttpClient Function()? clientFactory})
      : _clientFactory = clientFactory ?? HttpClient.new;
  final HttpClient Function() _clientFactory;

  Future<Map<String, dynamic>> _postJson(
      String gatewayUrl, String path, Map<String, dynamic> body) async {
    final client = _clientFactory()
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client
          .postUrl(Uri.parse('${_trimSlash(gatewayUrl)}$path'))
          .timeout(const Duration(seconds: 10));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final resp = await req.close().timeout(const Duration(seconds: 10));
      final text = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('gateway response not json object');
      }
      if (resp.statusCode != 200) {
        throw StateError('${decoded['msg'] ?? 'HTTP ${resp.statusCode}'}');
      }
      return decoded;
    } finally {
      client.close(force: true);
    }
  }

  static String _trimSlash(String s) =>
      s.endsWith('/') ? s.substring(0, s.length - 1) : s;

  /// 认领配对 token，换一次性 Cookie 上传 token。
  /// 成功后调用方保存 gatewayUrl 为解析服务地址。
  Future<String> claimPairing(PairingPayload payload) async {
    final r = await _postJson(
        payload.gatewayUrl, '/pair/claim', {'token': payload.token});
    final data = (r['data'] as Map?)?.cast<String, dynamic>() ?? r;
    final upload = '${data['upload_token'] ?? ''}';
    if (upload.isEmpty) throw StateError('gateway did not return upload_token');
    return upload;
  }

  /// 上传 Cookie 到用户自己的网关。[consent] 必须为 true
  /// （用户显式确认），否则拒绝——代码层兜底防误发。
  Future<int> uploadCookies({
    required String gatewayUrl,
    required String uploadToken,
    required String netscape,
    required bool consent,
  }) async {
    if (!consent) {
      throw StateError('cookie upload requires explicit user consent');
    }
    if (countNetscapeCookies(netscape) == 0) {
      throw StateError('no cookies to upload');
    }
    final r = await _postJson(gatewayUrl, '/cookies', {
      'upload_token': uploadToken,
      'cookies_netscape': netscape,
    });
    final data = (r['data'] as Map?)?.cast<String, dynamic>() ?? r;
    return (data['cookie_count'] as num?)?.toInt() ??
        (data['count'] as num?)?.toInt() ??
        countNetscapeCookies(netscape);
  }
}
