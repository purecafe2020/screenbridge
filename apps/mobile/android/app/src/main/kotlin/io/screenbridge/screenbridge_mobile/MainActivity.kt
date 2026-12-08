package io.screenbridge.screenbridge_mobile

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.screenbridge.screenbridge_mobile.adb.AdbBridge
import io.screenbridge.screenbridge_mobile.media.MediaBridge
import io.screenbridge.screenbridge_mobile.storage.StorageBridge

class MainActivity : FlutterActivity() {

    private var storageBridge: StorageBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val bridge = AdbBridge(applicationContext)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AdbBridge.CHANNEL)
            .setMethodCallHandler(bridge)

        val sb = StorageBridge(this)
        storageBridge = sb
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, StorageBridge.CHANNEL)
            .setMethodCallHandler(sb)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MediaBridge.CHANNEL)
            .setMethodCallHandler(MediaBridge())
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        storageBridge?.onActivityResult(requestCode, resultCode, data)
    }
}
