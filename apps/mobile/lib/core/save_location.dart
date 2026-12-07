import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'l10n.dart';
import 'license.dart';

/// 保存位置：默认存系统相册（ScreenBridge 相册）。
/// 注册版可授权一个自定义文件夹（Android SAF），截图/录像同时存一份过去。
/// 尊重平台约束：自定义目录只在 Android 可用；iOS/桌面维持相册。
class SaveLocation {
  SaveLocation._();

  static const MethodChannel _ch = MethodChannel('io.screenbridge/storage');
  static const String _modeFile = '.sb_save_mode';

  /// 'album'（默认） 或 'custom'（SAF 自定义目录）
  static String _mode = 'album';
  static String _customName = '';
  static bool get isCustom => _mode == 'custom' && _customName.isNotEmpty;
  static String get displayName => isCustom ? _customName : S.tr('相册 ScreenBridge');
  static bool get canUseCustom => License.isPro; // 自定义目录是注册版功能

  static Future<void> load() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}$_modeFile');
      if (!f.existsSync()) return;
      final parts = f.readAsStringSync().trim().split('|');
      if (parts.isNotEmpty && parts[0] == 'custom' && parts.length > 1) {
        _mode = 'custom';
        _customName = parts[1];
      }
    } catch (_) {}
  }

  /// 让用户用系统文件选择器授权一个文件夹。返回显示名，取消返回 null。
  /// 仅注册版、仅 Android。
  static Future<String?> pickFolder() async {
    try {
      final name = await _ch.invokeMethod<String>('pickFolder');
      if (name == null || name.isEmpty) return null;
      _mode = 'custom';
      _customName = name;
      await _persist();
      return name;
    } on PlatformException catch (e) {
      throw Exception(e.message ?? 'pickFolder failed');
    }
  }

  /// 恢复默认（相册）。
  static Future<void> useAlbum() async {
    _mode = 'album';
    _customName = '';
    await _persist();
  }

  /// 把一个本地文件复制到当前保存位置（相册由调用方用 Gal 存；这里只处理自定义目录）。
  /// 返回是否成功复制。
  static Future<bool> saveCopy(String sourcePath) async {
    if (!isCustom) return false;
    try {
      final ok = await _ch.invokeMethod<bool>('saveFile', {'path': sourcePath});
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _persist() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}$_modeFile');
      await f.writeAsString('$_mode|$_customName');
    } catch (_) {}
  }
}
