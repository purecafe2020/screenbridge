import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'core/app_data.dart';
import 'core/app_theme.dart';
import 'core/background_audio.dart';
import 'core/channel_fav.dart';
import 'core/desktop_bridge.dart';
import 'core/growth.dart';
import 'core/l10n.dart';
import 'core/license.dart';
import 'core/live_push.dart';
import 'core/media_cache.dart';
import 'core/parse_backend.dart';
import 'core/playback_probe.dart';
import 'core/play_history.dart';
import 'core/profile.dart';
import 'core/save_location.dart';
import 'core/share_card.dart';
import 'core/stream_download.dart';
import 'core/updater.dart';
import 'core/share_gallery.dart';
import 'core/url_history.dart';
import 'core/watermark.dart';
import 'ui/home_page.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // 便携模式检测必须在任何读配置之前：exe 同目录有 portable.txt
  // 则数据落 portable-data/，否则系统目录（见 core/app_data.dart）。
  await AppData.init();
  await AppData.cleanupRetiredStores(); // 清理已撤除功能的孤儿配置
  S.initFromPlatform(); // 根据系统语言初始化中/英
  await S.loadPersistedLang(); // 用户手动选过的语言优先（重启保留）
  await ThemePrefs.load(); // 外观偏好（默认浅色，用户选过则重启保留）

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
  await SaveLocation.load(); // 加载保存位置偏好
  await installEgressProxyOverride(); // 解析出口与 mpv 同源（系统代理）
  await ParseBackend.load(); // 加载解析服务后端（可选，未配置=仅引导）
  await UrlHistory.load(); // 加载源流地址历史
  await ShareGallery.load(); // 加载作品墙索引 + 分享后本地处理设置
  await ChannelFav.load(); // 加载频道收藏
  await Growth.load(); // 加载推广入口封存状态（Star 历史最高值）
  await DownloadGuard.load(); // 加载整文件下载的首次合规确认状态
  await RelayConsent.load(); // 加载转推的首次合规确认状态
  await DownloadQuota.load(); // 加载整文件下载的每日量计数
  await Profile.load(); // 加载个人资料（分享卡署名）
  await ShareCardPrefs.load(); // 加载分享卡模板偏好
  await Updater.loadCustomDir(); // 加载更新包自定义保存位置
  await BgPlayPrefs.load(); // 加载熄屏播放开关偏好
  await PlayHistory.load(); // 加载断点续播/最近播放
  await MediaCache.load(); // 加载离线缓存文件夹与索引
  await initBackgroundAudio(); // 熄屏/后台播放媒体会话（仅 Android）
  unawaited(Growth.refresh()); // 后台刷新 Star 数，失败静默

  runApp(const ScreenBridgeApp());
}

class ScreenBridgeApp extends StatelessWidget {
  const ScreenBridgeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: S.langNotifier,
      builder: (context, lang, _) => ValueListenableBuilder<ThemeMode>(
        valueListenable: ThemePrefs.modeNotifier,
        builder: (context, themeMode, _) => MaterialApp(
          title: 'ScreenBridge',
          debugShowCheckedModeBanner: false,
          // 原型令牌主题（AppTheme 内只构建一次）；默认浅色，可切深色/跟随系统。
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: themeMode,
          // 用 ValueKey(lang) 强制语言变化时重建首页子树，让 S.tr() 重新取值。
          // 不能是 const HomePage()，否则 Flutter 复用同一个实例不重建 → 首页不刷新。
          home: HomePage(key: ValueKey<String>(lang)),
        ),
      ),
    );
  }
}
