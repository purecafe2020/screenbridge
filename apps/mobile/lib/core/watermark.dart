import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'disclaimer.dart';
import 'license.dart';

/// 水印偏好：只服务注册版。免费版永远固定「ScreenBridge」浅水印，不可改、不可关。
///
/// 偏好存在应用私有目录，离线可用、无后端。切换水印设置立即生效（下次截图）。
class Watermark {
  Watermark._();

  static const String _defaultText = 'ScreenBridge';
  static String _text = _defaultText;
  static bool _enabled = true;

  static String get text => _text;
  static bool get enabled => _enabled;

  /// 启动时加载（仅注册版读取；免费版不会被用户改过）。
  static Future<void> load() async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      final lines = f.readAsStringSync().split('\n');
      if (lines.isNotEmpty && lines[0].isNotEmpty) _text = lines[0];
      if (lines.length > 1) _enabled = lines[1] == '1';
    } catch (_) {}
  }

  /// 保存偏好：免费版拒绝写入（强制默认），注册版才真正存。
  static Future<bool> save({required String text, required bool enabled}) async {
    if (!License.canRemoveWatermark) return false;
    final clean = text.trim().isEmpty ? _defaultText : text.trim();
    _text = clean;
    _enabled = enabled;
    try {
      final f = await _file();
      await f.writeAsString('$clean\n${enabled ? '1' : '0'}');
    } catch (_) {}
    return true;
  }

  /// 恢复默认（注册版用）。
  static Future<void> reset() => save(text: _defaultText, enabled: true);

  /// 统一入口：把一张截图按当前授权+偏好处理。
  /// - 免费版：固定默认浅水印
  /// - 注册版开启：自定义文字水印
  /// - 注册版关闭：原图返回，不加任何水印
  static Future<Uint8List> apply(Uint8List source) async {
    final useDefault = !License.canRemoveWatermark;
    if (!useDefault && !_enabled) return source;
    final text = useDefault ? _defaultText : _text;
    return applyLightWatermark(source, text: text);
  }

  static Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}.sb_watermark');
  }
}

/// 水印设置弹窗的异常（保留给后续扩展）。
class WatermarkException implements Exception {
  const WatermarkException(this.message);
  final String message;
}

/// 供 UI 使用：是否允许进入水印设置页。
bool get canEditWatermark => License.canRemoveWatermark;

/// 供 UI 使用：水印当前文字（免费版恒为默认）。
String effectiveWatermarkText() =>
    License.canRemoveWatermark ? Watermark.text : Watermark._defaultText;
