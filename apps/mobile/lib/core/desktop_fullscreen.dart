import 'dart:io';

import 'package:flutter/services.dart';

/// Windows OS 级真全屏（自有 MethodChannel，runner 实现）。
/// 此前全屏只填应用窗口，桌面用户看到的不是真全屏。
const _channel = MethodChannel('screenbridge/window');

Future<void> setDesktopFullScreen(bool fullscreen) async {
  if (!Platform.isWindows) return;
  try {
    await _channel.invokeMethod('setFullScreen', fullscreen);
  } catch (_) {
    // 通道不可用时退回应用内全屏，不阻断播放
  }
}
