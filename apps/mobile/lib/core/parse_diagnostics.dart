import 'version.dart';

/// 解析诊断一键复制（2026-12-15）：失败时用户复制一份
/// 完整日志发给开发者，少来回截图。只记平台/客户端/
/// 候选形态/探针/错误/版本；绝不记 Cookie、Token、
/// 完整签名地址（地址只留主机+首段路径）。

/// 地址脱敏：scheme://host[:port]/首段/…，其余路径段
/// 与查询串全去掉（路径后段常含签名 token，如
/// /video/<sig>/file.mp4；首段多为资源类别可保留定位）。
String redactUrlForDiagnostics(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty) return '(invalid-url)';
  final port = uri.hasPort ? ':${uri.port}' : '';
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return '${uri.scheme}://${uri.host}$port';
  final first = segments.first;
  // 首段本身像长 token 时也不留
  final safeFirst =
      RegExp(r'^[A-Za-z0-9_\-]{32,}$').hasMatch(first) ? '…' : first;
  final tail = segments.length > 1 ? '/…' : '';
  return '${uri.scheme}://${uri.host}$port/$safeFirst$tail';
}

/// 文本脱敏：Cookie/Authorization 整行、Bearer、签名类
/// 查询参数、URL userinfo 全抹（P1 审计：旧实现只抹
/// 第一个 \S+，Cookie 后半截与 sig= 参数全漏）。
String redactSecrets(String text) {
  var out = text;
  // Cookie / Set-Cookie / Authorization 整行（到行尾）
  out = out.replaceAllMapped(
    RegExp(r'(cookie|set-cookie|authorization|proxy-authorization)\s*[:=][^\n]*',
        caseSensitive: false),
    (m) => '${m.group(1)}=<redacted>',
  );
  // Bearer token（无 Authorization 前缀时）
  out = out.replaceAllMapped(
    RegExp(r'\bBearer\s+\S+', caseSensitive: false),
    (_) => 'Bearer <redacted>',
  );
  // 签名/凭据类查询参数
  out = out.replaceAllMapped(
    RegExp(
        r'([?&](?:sig|lsig|pot|signature|key|auth_key|x-amz-signature|token|access_token|api_key|apikey|password|secret|session|auth)=)[^&\s]*',
        caseSensitive: false),
    (m) => '${m.group(1)}<redacted>',
  );
  // key=value 形态的 token/secret 等（非查询串）
  out = out.replaceAllMapped(
    RegExp(r'\b(token|access_token|api_key|apikey|password|secret|auth_key)\s*[:=]\s*\S+',
        caseSensitive: false),
    (m) => '${m.group(1)}=<redacted>',
  );
  // URL userinfo：scheme://user:pass@host
  out = out.replaceAllMapped(
    RegExp(r'(://)[^/@\s]+@'),
    (m) => '${m.group(1)}<redacted>@',
  );
  // 长签名串（疑似 sig/token 值）截断
  out = out.replaceAllMapped(
    RegExp(r'\b[A-Za-z0-9_\-]{48,}\b'),
    (_) => '<redacted-long>',
  );
  return out;
}

class ParseDiagnostics {
  ParseDiagnostics({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final List<String> _lines = [];
  static const int maxLines = 200;

  void log(String stage, String message) {
    if (_lines.length >= maxLines) _lines.removeAt(0);
    final t = _now().toIso8601String();
    _lines.add('[$t] $stage: ${redactSecrets(message)}');
  }

  void logUrl(String stage, String url, [String extra = '']) {
    log(stage, '${redactUrlForDiagnostics(url)} $extra'.trim());
  }

  bool get isEmpty => _lines.isEmpty;

  String format({
    required String platform,
    String sourceUrl = '',
    String status = '',
  }) {
    final b = StringBuffer()
      ..writeln('ScreenBridge diagnostics')
      ..writeln('version: $appVersion')
      ..writeln('platform: $platform')
      ..writeln('time: ${_now().toIso8601String()}');
    if (sourceUrl.isNotEmpty) {
      b.writeln('source: ${redactUrlForDiagnostics(sourceUrl)}');
    }
    if (status.isNotEmpty) b.writeln('status: ${redactSecrets(status)}');
    b.writeln('---');
    for (final l in _lines) {
      b.writeln(l);
    }
    return b.toString().trimRight();
  }

  void clear() => _lines.clear();
}
