import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'core/desktop_bridge.dart';
import 'core/l10n.dart';
import 'core/license.dart';
import 'core/watermark.dart';
import 'ui/home_page.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  S.initFromPlatform(); // 根据系统语言初始化中/英

  // Headless bridge check: screenbridge_mobile.exe --bridge-selftest
  // Used to verify the Windows build without a GUI.
  if (args.contains('--bridge-selftest')) {
    var code = 0;
    try {
      await DesktopBridge.instance.ensureStarted();
      // A closed port must produce a structured error, not a crash.
      await DesktopBridge.instance.connect('127.0.0.1', 65534);
      stdout.writeln('FAIL: closed port unexpectedly connected');
      code = 2;
    } on DesktopBridgeException catch (e) {
      stdout.writeln('BRIDGE OK: $e');
    } catch (e) {
      stdout.writeln('FAIL: $e');
      code = 3;
    } finally {
      await DesktopBridge.instance.shutdown();
    }
    exit(code);
  }

  // 初始化 libmpv（源流播放器）。Windows headless 自测上面已 exit，不会走到这里。
  MediaKit.ensureInitialized();
  await License.load(); // 加载商用授权码（若有）
  await Watermark.load(); // 加载水印偏好（仅注册版生效）

  runApp(const ScreenBridgeApp());
}

class ScreenBridgeApp extends StatelessWidget {
  const ScreenBridgeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: S.langNotifier,
      builder: (context, lang, _) => MaterialApp(
        title: 'ScreenBridge',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          useMaterial3: true,
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF3DDC97),
            brightness: Brightness.dark,
          ),
        ),
        home: const HomePage(),
      ),
    );
  }
}
