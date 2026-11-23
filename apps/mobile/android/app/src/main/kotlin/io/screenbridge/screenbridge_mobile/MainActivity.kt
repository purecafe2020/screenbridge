package io.screenbridge.screenbridge_mobile

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.screenbridge.screenbridge_mobile.adb.AdbBridge

class MainActivity : FlutterActivity() {

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val bridge = AdbBridge(applicationContext)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AdbBridge.CHANNEL)
            .setMethodCallHandler(bridge)
    }
}
