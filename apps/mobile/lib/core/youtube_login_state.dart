import 'dart:io';

import 'app_data.dart';

/// YouTube 自有账号登录解析的本机开关（flag）。
///
/// 只存一个布尔：用户是否在设置里用自己的账号登录过 YouTube
/// 并同意在游客解析被机器人检查/要求登录时，借 WebView 里
/// 的登录会话重试解析。登录会话本身只留在 WebView（Android
/// 系统 WebView / Windows WebView2）的默认会话里，App 不
/// 读取、不导出、不落盘任何 Cookie；这里落盘的只有开关。
///
/// 关掉开关只是不再借登录态解析，并不会清除 WebView 里的
/// 登录会话（要彻底退出，需在登录页里于 YouTube 页面内
/// 退出账号）——设置页文案如实说明这一点。
class YoutubeLoginState {
  YoutubeLoginState._();

  static const fileName = '.sb_yt_login';

  static bool? _cached;

  /// 是否已开启登录解析（进程内缓存，设置页改动后即时生效）。
  /// 读不到文件/目录不可用时按未开启处理，绝不拖垮解析。
  static Future<bool> isEnabled() async {
    final cached = _cached;
    if (cached != null) return cached;
    var enabled = false;
    try {
      final dir = await AppData.documents();
      final f = File('${dir.path}${Platform.pathSeparator}$fileName');
      if (f.existsSync()) {
        enabled = parseYoutubeLoginFlag(f.readAsStringSync());
      }
    } catch (_) {
      enabled = false;
    }
    _cached = enabled;
    return enabled;
  }

  static Future<void> setEnabled(bool value) async {
    _cached = value;
    try {
      final dir = await AppData.documents();
      await File('${dir.path}${Platform.pathSeparator}$fileName')
          .writeAsString(encodeYoutubeLoginFlag(value), flush: true);
    } catch (_) {
      // 落盘失败只影响重启后记忆，本次进程内开关仍生效。
    }
  }

  /// 单测注入：清掉进程内缓存，强迫下次重新读文件。
  static void debugResetCache() => _cached = null;
}

/// flag 文件内容解析（纯函数）：只有 '1' 算开启，其余
/// （空、'0'、损坏内容）一律未开启——宁可不借登录态，
/// 不可误判已登录。
bool parseYoutubeLoginFlag(String? content) => content?.trim() == '1';

/// flag 文件内容编码（纯函数）。
String encodeYoutubeLoginFlag(bool enabled) => enabled ? '1' : '0';
