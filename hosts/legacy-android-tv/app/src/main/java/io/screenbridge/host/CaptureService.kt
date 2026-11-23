package io.screenbridge.host

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.PixelFormat
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.DisplayMetrics
import android.view.WindowManager
import fi.iki.elonen.NanoHTTPD
import java.security.SecureRandom
import java.util.UUID

/**
 * 前台服务：持有 MediaProjection，跑 HTTP 服务与 UDP 广播。
 *
 * Android 14 起 MediaProjection 必须挂在 foregroundServiceType=mediaProjection 的服务里，
 * 且必须先注册 MediaProjection.Callback 再 createVirtualDisplay，否则会抛 IllegalStateException。
 */
class CaptureService : Service() {

    companion object {
        const val ACTION_START = "io.screenbridge.host.START"
        const val ACTION_STOP = "io.screenbridge.host.STOP"
        const val EXTRA_RESULT_CODE = "resultCode"
        const val EXTRA_RESULT_DATA = "resultData"

        private const val CHANNEL_ID = "screenbridge_service"
        private const val NOTIF_ID = 1001

        @Volatile
        var isRunning: Boolean = false
            private set

        @Volatile
        var pin: String = ""
            private set

        @Volatile
        var localIp: String = "0.0.0.0"
            private set

        @Volatile
        var pairedClients: Int = 0
    }

    private var projection: MediaProjection? = null
    private var capturer: ScreenCapturer? = null
    private var server: HostServer? = null
    private var discovery: Discovery? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    private var shuttingDown = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                shutdown()
                stopSelf()
                return START_NOT_STICKY
            }
            else -> startCapture(intent)
        }
        return START_STICKY
    }

    override fun onDestroy() {
        shutdown()
        super.onDestroy()
    }

    // -------------------------------------------------------------------------

    private fun startCapture(intent: Intent?) {
        if (isRunning) return

        createChannel()
        startForegroundCompat(buildNotification())

        val resultCode = intent?.getIntExtra(EXTRA_RESULT_CODE, 0) ?: 0
        @Suppress("DEPRECATION")
        val data: Intent? = if (Build.VERSION.SDK_INT >= 33) {
            intent?.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
        } else {
            intent?.getParcelableExtra(EXTRA_RESULT_DATA)
        }

        if (data == null || resultCode == 0) {
            stopSelf()
            return
        }

        val mpm = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        val mp = mpm.getMediaProjection(resultCode, data)
        if (mp == null) {
            stopSelf()
            return
        }
        projection = mp

        // 必须先注册回调（Android 14 强制），再创建 VirtualDisplay
        mp.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() {
                // 用户在系统弹窗里点了「停止共享」
                shutdown()
                stopSelf()
            }
        }, mainHandler)

        val metrics = realDisplayMetrics()
        capturer = ScreenCapturer(mp, metrics.widthPixels, metrics.heightPixels, metrics.densityDpi)

        pin = generatePin()
        pairedClients = 0

        val deviceId = loadDeviceId()
        val deviceName = Build.MODEL ?: "Android TV"

        server = HostServer(
            deviceId = deviceId,
            deviceName = deviceName,
            displayWidth = metrics.widthPixels,
            displayHeight = metrics.heightPixels,
            pinProvider = { pin },
            capturerProvider = { capturer },
            onPairSuccess = { pairedClients++ },
        ).also {
            try {
                it.start(NanoHTTPD.SOCKET_READ_TIMEOUT, false)
            } catch (t: Throwable) {
                android.util.Log.e("ScreenBridge", "HTTP 启动失败", t)
            }
        }

        discovery = Discovery(deviceId, deviceName, Protocol.HTTP_PORT).also {
            it.start(this)
            localIp = it.localIp
        }

        isRunning = true
        android.util.Log.i("ScreenBridge", "服务已启动 http://$localIp:${Protocol.HTTP_PORT} PIN=$pin")
    }

    private fun shutdown() {
        if (shuttingDown) return
        shuttingDown = true

        try {
            server?.stop()
        } catch (_: Throwable) {
        }
        try {
            discovery?.stop()
        } catch (_: Throwable) {
        }
        try {
            capturer?.release()
        } catch (_: Throwable) {
        }
        try {
            projection?.stop()
        } catch (_: Throwable) {
        }
        TokenStore.revokeAll()

        server = null
        discovery = null
        capturer = null
        projection = null

        isRunning = false
        pin = ""
        localIp = "0.0.0.0"
        pairedClients = 0
        shuttingDown = false
    }

    // -------------------------------------------------------------------------
    // 通知
    // -------------------------------------------------------------------------

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < 26) return
        val nm = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.notif_channel),
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            setShowBadge(false)
        }
        nm?.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle(getString(R.string.notif_title))
            .setContentText(getString(R.string.notif_text))
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setOngoing(true)
            .build()
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIF_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        } else {
            startForeground(NOTIF_ID, notification)
        }
    }

    // -------------------------------------------------------------------------
    // 工具
    // -------------------------------------------------------------------------

    private fun realDisplayMetrics(): DisplayMetrics {
        val metrics = DisplayMetrics()
        @Suppress("DEPRECATION")
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        @Suppress("DEPRECATION")
        wm.defaultDisplay.getRealMetrics(metrics)
        return metrics
    }

    private fun generatePin(): String {
        val random = SecureRandom()
        return (100000 + random.nextInt(900000)).toString()
    }

    private fun loadDeviceId(): String {
        val prefs = getSharedPreferences("screenbridge", MODE_PRIVATE)
        prefs.getString("deviceId", null)?.let { return it }
        val id = UUID.randomUUID().toString().replace("-", "").take(16)
        prefs.edit().putString("deviceId", id).apply()
        return id
    }
}
