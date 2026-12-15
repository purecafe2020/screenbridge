package io.screenbridge.screenbridge_mobile

import android.content.Intent
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.screenbridge.screenbridge_mobile.adb.AdbBridge
import io.screenbridge.screenbridge_mobile.magnet.MagnetForegroundService
import io.screenbridge.screenbridge_mobile.media.MediaBridge
import io.screenbridge.screenbridge_mobile.storage.StorageBridge
import io.screenbridge.screenbridge_mobile.web.DouyinWebBridge

// AudioServiceActivity 是 FlutterActivity 子类，为熄屏/后台播放的
// 媒体会话提供正确的 Activity 衔接；原有 MethodChannel 注册不变。
class MainActivity : AudioServiceActivity() {

    private var storageBridge: StorageBridge? = null
    private var webBridge: DouyinWebBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val bridge = AdbBridge(applicationContext)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AdbBridge.CHANNEL)
            .setMethodCallHandler(bridge)

        // 电视画面推流字节流（v0.18）
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, AdbBridge.TV_STREAM_CHANNEL)
            .setStreamHandler(bridge)

        val sb = StorageBridge(this)
        storageBridge = sb
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, StorageBridge.CHANNEL)
            .setMethodCallHandler(sb)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MediaBridge.CHANNEL)
            .setMethodCallHandler(MediaBridge())

        // 分享页 WebView 加载桥（抖音/通用平台/视频号：页面 JS 自行
        // 运行，Dart 侧提取播放地址；视频号另含元宝登录页入口）
        // 磁力下载前台服务保活
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MagnetForegroundService.CHANNEL)
            .setMethodCallHandler { call, result ->
                MagnetForegroundService.handle(applicationContext, call, result)
            }

        val wb = DouyinWebBridge(this)
        webBridge = wb
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DouyinWebBridge.CHANNEL)
            .setMethodCallHandler(wb)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        storageBridge?.onActivityResult(requestCode, resultCode, data)
        webBridge?.onActivityResult(requestCode, resultCode, data)
    }
}
