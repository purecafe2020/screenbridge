package io.screenbridge.host

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.Button
import android.widget.TextView
import android.widget.Toast

/**
 * Android TV / 智能投影上的主界面。
 *
 * 设计原则：服务默认关闭，必须用户在大屏上主动点击开启；
 * PIN 与地址常驻可见，让用户随时知道「谁在什么位置可以连过来」。
 */
class MainActivity : Activity() {

    private lateinit var statusText: TextView
    private lateinit var pinText: TextView
    private lateinit var addrText: TextView
    private lateinit var toggleButton: Button

    private val handler = Handler(Looper.getMainLooper())
    private var pendingStart = false

    private val ticker = object : Runnable {
        override fun run() {
            refreshUi()
            handler.postDelayed(this, 800)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        statusText = findViewById(R.id.statusText)
        pinText = findViewById(R.id.pinText)
        addrText = findViewById(R.id.addrText)
        toggleButton = findViewById(R.id.toggleButton)

        toggleButton.setOnClickListener {
            if (CaptureService.isRunning) {
                stopService()
            } else {
                requestCapture()
            }
        }

        requestNotificationPermissionIfNeeded()
    }

    override fun onResume() {
        super.onResume()
        handler.post(ticker)
    }

    override fun onPause() {
        handler.removeCallbacks(ticker)
        super.onPause()
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    // -------------------------------------------------------------------------

    private fun requestCapture() {
        val mpm = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        pendingStart = true
        startActivityForResult(mpm.createScreenCaptureIntent(), REQ_CAPTURE)
    }

    @Deprecated("Android 11+ 建议用 ActivityResultContract，此处为避免引入 androidx 保持零依赖")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_CAPTURE) return

        if (resultCode != RESULT_OK || data == null) {
            pendingStart = false
            toast("已取消录屏授权")
            return
        }

        val intent = Intent(this, CaptureService::class.java).apply {
            action = CaptureService.ACTION_START
            putExtra(CaptureService.EXTRA_RESULT_CODE, resultCode)
            putExtra(CaptureService.EXTRA_RESULT_DATA, data)
        }
        if (Build.VERSION.SDK_INT >= 26) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
        pendingStart = false
        handler.postDelayed({ refreshUi() }, 500)
    }

    private fun stopService() {
        val intent = Intent(this, CaptureService::class.java).apply {
            action = CaptureService.ACTION_STOP
        }
        startService(intent)
        handler.postDelayed({ refreshUi() }, 300)
    }

    private fun refreshUi() {
        if (CaptureService.isRunning) {
            statusText.text = "● 服务运行中"
            statusText.setTextColor(0xFF3DDC97.toInt())
            pinText.text = CaptureService.pin
            addrText.text = "http://${CaptureService.localIp}:${Protocol.HTTP_PORT}" +
                "    已配对 ${CaptureService.pairedClients} 台设备"
            toggleButton.text = "关闭服务"
        } else {
            statusText.text = "○ 服务未开启"
            statusText.setTextColor(0xFF8892A0.toInt())
            pinText.text = "------"
            addrText.text = ""
            toggleButton.text = "开启服务"
        }
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT < 33) return
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_NOTIF)
    }

    private fun toast(message: String) {
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show()
    }

    companion object {
        private const val REQ_CAPTURE = 2001
        private const val REQ_NOTIF = 2002
    }
}
