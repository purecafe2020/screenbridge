import 'version.dart';

/// 解析诊断一键复制（2026-12-15）：失败时用户复制一份
/// 完整日志发给开发者，少来回截图。只记平台/客户端/
/// 候选形态/探针/错误/版本；绝不记 Cookie、Token、
/// 完整签名地址（地址只留主机+路径，查询串全脱敏）。

/// 地址脱敏：只留 scheme://host/path，查询串与片段去掉
/// （googlevideo/抖音签名都在查询串里）。
String redactUrlForDiagnostics(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty) return '(invalid-url)';
  return '${uri.scheme}://${uri.host}${uri.path}';
}

/// 文本脱敏：抹掉疑似 cookie/token/authorization 的值。
String redactSecrets(String text) {
  var out = text;
  out = out.replaceAllMapped(
    RegExp(r'(cookie|token|authorization|set-cookie)\s*[:=]\s*\S+',
        caseSensitive: false),
    (m) => '${m.group(1)}=<redacted>',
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
