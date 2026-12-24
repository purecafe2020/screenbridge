package io.screenbridge.screenbridge_mobile.adb

import android.content.Context
import android.content.SharedPreferences
import android.provider.Settings
import android.os.Handler
import android.os.Looper
import com.flyfishxu.kadb.Kadb
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.runBlocking
import java.util.concurrent.Executors

/**
 * Flutter <-> ADB 的桥。
 *
 * 设计约束：
 * 1. 所有网络操作必须在工作线程，MethodChannel 的回调默认在主线程。
 * 2. 结果必须回抛到主线程，否则 Flutter 侧会报 "Reply already submitted" 之外的诡异问题。
 * 3. 内部错误统一转成 ADB_ERROR(code, message)，Flutter 侧按 code 分支。
 */
class AdbBridge(private val context: Context) : MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    init {
        // ADB 授权是按「主机密钥」记住的。默认 Kadb 每次进程启动都可能换密钥，
        // 电视就会反复弹「允许调试」，即使勾了「始终允许」也没用。
        // 把密钥固定存在 App 私有目录，重进 App 就是同一台「电脑」。
        try {
            val keyFile = java.io.File(context.applicationContext.filesDir, "adbkey.pem")
            com.flyfishxu.kadb.cert.KadbCert.configure(FileKeyStore(keyFile))
        } catch (t: Throwable) {
            android.util.Log.w("ScreenBridge", "keystore init failed: ${t.message}")
        }
    }

    /** 把 ADB 主机密钥存在 App 私有目录，避免每次进程启动换密钥导致电视反复要授权 */
    private class FileKeyStore(private val file: java.io.File) :
        com.flyfishxu.kadb.cert.KadbPrivateKeyStore {
        override fun readPrivateKeyPem(): ByteArray =
            if (file.exists()) file.readBytes() else ByteArray(0)

        override fun writePrivateKeyPemAtomic(bytes: ByteArray) {
            val temp = java.io.File(file.path + ".tmp")
            temp.writeBytes(bytes)
            if (file.exists()) file.delete()
            temp.renameTo(file)
        }

        override fun clear() {
            if (file.exists()) file.delete()
        }
    }

    companion object {
        const val CHANNEL = "io.screenbridge/adb"
        const val TV_STREAM_CHANNEL = "io.screenbridge/adb_tv_stream"
        private const val RECORD_REMOTE = "/data/local/tmp/sb_record.mp4"
        private const val RECORD_MAX_SECONDS = 180
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()

    private var discovery: NsdDiscovery? = null

    @Volatile
    private var kadb: Kadb? = null

    @Volatile
    private var connectedHost: String? = null

    @Volatile
    private var connectedPort: Int = 0

    @Volatile
    private var recording = false

    @Volatile
    private var recordStartedAt = 0L

    // —— 电视画面推流字节流（v0.18） ——
    @Volatile
    private var tvStreamSink: EventChannel.EventSink? = null

    @Volatile
    private var tvStreaming = false

    @Volatile
    private var tvStreamHandle: AutoCloseable? = null

    // -------------------------------------------------------------------------
    // 已连接设备持久化
    // -------------------------------------------------------------------------

    private fun prefs(): SharedPreferences =
        context.applicationContext.getSharedPreferences("screenbridge_devices", Context.MODE_PRIVATE)

    private fun deviceKey(host: String, port: Int) = "$host:$port"

    /** 从 "host:port" 反解，用 lastIndexOf 以支持 IPv6 地址中的冒号。 */
    private fun splitKey(key: String): Pair<String, Int>? {
        val i = key.lastIndexOf(':')
        if (i <= 0) return null
        val port = key.substring(i + 1).toIntOrNull() ?: return null
        return key.substring(0, i) to port
    }

    private fun saveDevice(host: String, port: Int, model: String) {
        val key = deviceKey(host, port)
        val p = prefs()
        val keys = (p.getStringSet("keys", emptySet()) ?: emptySet()).toMutableSet()
        keys.add(key)
        p.edit()
            .putStringSet("keys", keys)
            .putString("name_$key", model.ifEmpty { host })
            .putLong("last_$key", System.currentTimeMillis())
            .putString("lastKey", key)
            .apply()
    }

    private fun deviceMap(key: String): Map<String, Any?>? {
        val (host, port) = splitKey(key) ?: return null
        val p = prefs()
        return mapOf(
            "host" to host,
            "port" to port,
            "name" to (p.getString("name_$key", "") ?: ""),
            "lastUsed" to (p.getLong("last_$key", 0L)),
            "key" to key,
        )
    }

    private fun lastDevice(): Map<String, Any?>? {
        val key = prefs().getString("lastKey", "") ?: return null
        if (key.isEmpty()) return null
        return deviceMap(key)
    }

    private fun savedDevices(): List<Map<String, Any?>> {
        val p = prefs()
        return (p.getStringSet("keys", emptySet()) ?: emptySet())
            .mapNotNull { deviceMap(it) }
            .sortedByDescending { it["lastUsed"] as Long }
    }

    // -------------------------------------------------------------------------
    // 分发
    // -------------------------------------------------------------------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            // 设备标识：ANDROID_ID 卸载重装不变，用于授权码绑定设备。
            "deviceId" -> result.success(
                try {
                    Settings.Secure.getString(
                        context.contentResolver,
                        Settings.Secure.ANDROID_ID
                    ) ?: ""
                } catch (_: Exception) { "" }
            )
            "startDiscovery" -> {
                startDiscovery()
                result.success(true)
            }

            "stopDiscovery" -> {
                stopDiscovery()
                result.success(true)
            }

            "devices" -> result.success(snapshotDevices())

            "lastDevice" -> result.success(lastDevice())

            "savedDevices" -> result.success(savedDevices())

            "forgetDevice" -> {
                val key = call.argument<String>("key")
                if (key != null) {
                    val p = prefs()
                    val keys = (p.getStringSet("keys", emptySet()) ?: emptySet()).toMutableSet()
                    keys.remove(key)
                    p.edit()
                        .putStringSet("keys", keys)
                        .remove("name_$key")
                        .remove("last_$key")
                        .also { editor ->
                            if (p.getString("lastKey", "") == key) editor.remove("lastKey")
                        }
                        .apply()
                }
                result.success(true)
            }

            "pair" -> async(result) { doPair(call) }

            "connect" -> async(result) { doConnect(call) }

            "disconnect" -> {
                doDisconnect()
                result.success(true)
            }

            "shell" -> async(result) { doShell(call) }

            "deviceInfo" -> async(result) { doDeviceInfo() }

            "captureToLocalFile" -> async(result) { doCapture(call) }

            "recordStart" -> async(result) { doRecordStart() }

            "recordStop" -> async(result) { doRecordStop() }

            "recordStatus" -> result.success(
                mapOf(
                    "recording" to recording,
                    "elapsedMs" to if (recording) System.currentTimeMillis() - recordStartedAt else 0L,
                )
            )

            "recordProbe" -> async(result) { recordProbe() }

            "tvStreamStart" -> async(result) {
                doTvStreamStart(call.argument<Int>("bitRate") ?: 4000000)
            }

            "tvStreamStop" -> async(result) { doTvStreamStop() }

            "decodeVideoFrame" -> {
                val path = call.argument<String>("path")
                if (path.isNullOrEmpty()) {
                    result.error("ADB_ERROR", "视频路径为空", null)
                } else {
                    try {
                        result.success(decodeVideoFrame(path))
                    } catch (t: Throwable) {
                        result.error(
                            "ADB_ERROR",
                            "${t.javaClass.simpleName}: ${t.message}",
                            null,
                        )
                    }
                }
            }

            "openFile" -> {
                val path = call.argument<String>("path")
                if (path.isNullOrEmpty()) {
                    result.error("ADB_ERROR", "文件路径为空", null)
                } else {
                    try {
                        openFile(path)
                        result.success(true)
                    } catch (t: Throwable) {
                        result.error(
                            "ADB_ERROR",
                            "${t.javaClass.simpleName}: ${t.message}",
                            null,
                        )
                    }
                }
            }

            "shareFile" -> {
                val path = call.argument<String>("path")
                val text = call.argument<String>("text")
                if (path.isNullOrEmpty()) {
                    result.error("ADB_ERROR", "文件路径为空", null)
                } else {
                    try {
                        shareFile(path, text)
                        result.success(true)
                    } catch (t: Throwable) {
                        result.error(
                            "ADB_ERROR",
                            "${t.javaClass.simpleName}: ${t.message}",
                            null,
                        )
                    }
                }
            }

            "shareToApp" -> {
                val path = call.argument<String>("path")
                val text = call.argument<String>("text")
                val pkg = call.argument<String>("package")
                if (path.isNullOrEmpty()) {
                    result.error("ADB_ERROR", "文件路径为空", null)
                } else {
                    try {
                        shareToApp(path, text, pkg)
                        result.success(true)
                    } catch (t: Throwable) {
                        result.error(
                            "ADB_ERROR",
                            "${t.javaClass.simpleName}: ${t.message}",
                            null,
                        )
                    }
                }
            }

            "openUrl" -> {
                val url = call.argument<String>("url")
                if (url.isNullOrEmpty()) {
                    result.error("ADB_ERROR", "网址为空", null)
                } else {
                    try {
                        openUrl(url)
                        result.success(true)
                    } catch (t: Throwable) {
                        result.error(
                            "ADB_ERROR",
                            "${t.javaClass.simpleName}: ${t.message}",
                            null,
                        )
                    }
                }
            }

            "installApk" -> {
                val path = call.argument<String>("path")
                if (path.isNullOrEmpty()) {
                    result.error("ADB_ERROR", "安装包路径为空", null)
                } else {
                    try {
                        installApk(path)
                        result.success(true)
                    } catch (t: Throwable) {
                        result.error("ADB_ERROR", "${t.javaClass.simpleName}: ${t.message}", null)
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun async(result: MethodChannel.Result, block: () -> Any?) {
        worker.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (t: Throwable) {
                // 带上异常类名：TLS 握手失败 / 连接被拒 / 超时 的排查方向完全不同
                val message = "${t.javaClass.simpleName}: ${t.message ?: "无错误信息"}"
                mainHandler.post { result.error("ADB_ERROR", message, null) }
            }
        }
    }

    // -------------------------------------------------------------------------
    // 发现
    // -------------------------------------------------------------------------

    private fun startDiscovery() {
        if (discovery != null) return
        discovery = NsdDiscovery(context.applicationContext).also { it.start() }
    }

    private fun stopDiscovery() {
        try {
            discovery?.stop()
        } catch (_: Throwable) {
        }
        discovery = null
    }

    private fun snapshotDevices(): Map<String, Any?> {
        val d = discovery
            ?: return mapOf(
                "status" to "STOPPED",
                "loading" to false,
                "devices" to emptyList<Map<String, Any?>>(),
            )

        val list = d.snapshot().map {
            mapOf(
                "name" to it.name,
                "host" to it.host,
                "port" to it.port,
                "kind" to it.kind,
                "service" to it.serviceType,
            )
        }

        return mapOf(
            "status" to "RUNNING",
            "loading" to false,
            "devices" to list,
        )
    }

    // -------------------------------------------------------------------------
    // 配对 / 连接
    // -------------------------------------------------------------------------

    private fun doPair(call: MethodCall): Map<String, Any?> {
        val host = call.argument<String>("host") ?: error("缺少 host")
        val port = call.argument<Int>("port") ?: error("缺少 port")
        val code = call.argument<String>("code") ?: error("缺少配对码")

        // Kadb.pair 是 suspend 函数，这里用 runBlocking 在工作线程里同步等待
        runBlocking { Kadb.pair(host, port, code) }
        return mapOf("ok" to true, "host" to host)
    }

    private fun doConnect(call: MethodCall): Map<String, Any?> {
        val host = call.argument<String>("host") ?: error("缺少 host")
        val requestedPort = call.argument<Int>("port") ?: error("缺少 port")

        doDisconnect()

        val attempts = ArrayList<String>()
        val triedPorts = LinkedHashSet<Int>()
        var connectedPort = 0
        var model = ""

        /**
         * 一次连接尝试。超时是必须的：TLS 端点收到明文 ADB 包时不会回任何数据，
         * 没有超时就表现为「界面一直转圈、没有任何报错」。
         */
        fun tryPort(port: Int): Boolean {
            if (!triedPorts.add(port)) return false
            val started = System.currentTimeMillis()

            val client = try {
                Kadb.create(host, port, 3000, 5000)
            } catch (t: Throwable) {
                attempts.add("$host:$port 创建客户端失败 ${t.javaClass.simpleName}: ${t.message}")
                return false
            }

            try {
                // 用 echo 做握手：shell 能通才算真的连上了
                val ping = client.shell("echo __sb_ok__")
                val ok = ping.exitCode == 0 && ping.output.contains("__sb_ok__")
                if (!ok) {
                    attempts.add(
                        "$host:$port ADB 无有效响应 exit=${ping.exitCode} " +
                            "output='${ping.output.take(60)}' (${System.currentTimeMillis() - started}ms)"
                    )
                    return false
                }

                val prop = client.shell("getprop ro.product.model")
                model = if (prop.exitCode == 0) prop.output.trim() else ""

                kadb = client
                connectedHost = host
                connectedPort = port
                attempts.add("$host:$port 成功 (${System.currentTimeMillis() - started}ms)")
                return true
            } catch (t: Throwable) {
                attempts.add(
                    "$host:$port ${t.javaClass.simpleName}: ${t.message} " +
                        "(${System.currentTimeMillis() - started}ms)"
                )
                return false
            } finally {
                if (connectedPort != port) {
                    try {
                        client.close()
                    } catch (_: Throwable) {
                    }
                }
            }
        }

        // 1) 用户填的端口优先
        tryPort(requestedPort)

        // 2) 若失败，自动尝试同一台设备上 mDNS 发现的「可连接」端点。
        //    最常见的错误就是把电视显示的「配对端口」当连接端口填了进来。
        if (connectedPort == 0) {
            discovery?.snapshot()
                ?.filter { it.kind != "pair" && it.host == host }
                ?.forEach { endpoint ->
                    if (connectedPort == 0) tryPort(endpoint.port)
                }
        }

        // 3) 老式「网络调试」电视的 5555
        if (connectedPort == 0 && requestedPort != 5555) {
            tryPort(5555)
        }

        val diagnostic = attempts.joinToString("\n")

        if (connectedPort == 0) {
            throw IllegalStateException("连接失败，已尝试以下端点：\n$diagnostic")
        }

        // 连接成功即记住，下次可一键重连
        saveDevice(host, connectedPort, model)

        return mapOf(
            "host" to host,
            "port" to connectedPort,
            "model" to model,
            "diagnostics" to diagnostic,
        )
    }

    private fun doDisconnect() {
        try {
            kadb?.close()
        } catch (_: Throwable) {
        }
        kadb = null
        connectedHost = null
        connectedPort = 0
    }

    // -------------------------------------------------------------------------
    // 命令
    // -------------------------------------------------------------------------

    private fun doShell(call: MethodCall): Map<String, Any?> {
        val command = call.argument<String>("command") ?: error("缺少 command")
        val client = kadb ?: error("尚未连接设备")
        val response = client.shell(command)
        return mapOf("exitCode" to response.exitCode, "output" to response.output)
    }

    private fun doDeviceInfo(): Map<String, Any?> {
        val client = kadb ?: error("尚未连接设备")
        fun prop(key: String): String =
            try {
                client.shell("getprop $key").output.trim()
            } catch (_: Throwable) {
                ""
            }

        val size = try {
            // 输出形如：Physical size: 1920x1080
            client.shell("wm size").output.lines()
                .firstOrNull { it.contains("x") }
                ?.substringAfter(":")
                ?.trim()
                .orEmpty()
        } catch (_: Throwable) {
            ""
        }

        return mapOf(
            "host" to connectedHost,
            "port" to connectedPort,
            "model" to prop("ro.product.model"),
            "brand" to prop("ro.product.brand"),
            "androidVersion" to prop("ro.build.version.release"),
            "sdk" to prop("ro.build.version.sdk"),
            "abi" to prop("ro.product.cpu.abi"),
            "resolution" to size,
        )
    }

    /**
     * 截一张图并下载到应用私有目录，返回本地绝对路径。
     *
     * 关键点：不能直接把 screencap 的输出从 shell 通道读回来 —— shell 通道带 PTY，
     * 二进制里的 0x0A 会被改写成 0x0D 0x0A，PNG 直接损坏。
     * 所以走「写远端文件 -> pull -> 删除远端文件」。
     */
    private fun doCapture(call: MethodCall): Map<String, Any?> {
        val client = kadb ?: error("尚未连接设备")

        val remote = "/data/local/tmp/sb_capture_${System.currentTimeMillis()}.png"
        val localDir = java.io.File(context.cacheDir, "captures").apply { mkdirs() }
        val local = java.io.File(localDir, localDir.listFiles()?.size?.let { "shot_$it.png" } ?: "shot.png")

        val started = System.currentTimeMillis()
        val shot = client.shell("screencap -p $remote")
        if (shot.exitCode != 0) {
            throw IllegalStateException("screencap 失败: ${shot.output.trim()}")
        }

        try {
            client.pull(local, remote)
        } finally {
            try {
                client.shell("rm -f $remote")
            } catch (_: Throwable) {
            }
        }

        if (!local.exists() || local.length() == 0L) {
            throw IllegalStateException("截图文件为空，可能是受保护内容（DRM）或权限不足")
        }

        val warning = if (local.length() < 20_000L) {
            "画面几乎是纯色（很可能被 DRM 保护或是黑屏）。系统无法截取受保护内容。"
        } else {
            ""
        }

        return mapOf(
            "path" to local.absolutePath,
            "bytes" to local.length(),
            "elapsedMs" to (System.currentTimeMillis() - started),
            "warning" to warning,
        )
    }

    // -------------------------------------------------------------------------
    // 录屏
    // -------------------------------------------------------------------------

    /**
     * 启动录制。用 nohup + 重定向让 screenrecord 在设备端脱离 shell 会话，
     * 否则 Kadb 的 shell() 会一直等它结束（最长 180 秒）而卡住调用线程。
     */
    private fun doRecordStart(): Map<String, Any?> {
        if (recording) throw IllegalStateException("已经在录制中")
        val client = kadb ?: error("尚未连接设备")

        val probe = client.shell("which screenrecord")
        if (probe.exitCode != 0 || probe.output.isBlank()) {
            throw IllegalStateException("这台电视没有 screenrecord 命令，无法录屏")
        }

        client.shell("rm -f $RECORD_REMOTE")
        client.shell("nohup screenrecord --time-limit $RECORD_MAX_SECONDS $RECORD_REMOTE >/dev/null 2>&1 &")
        Thread.sleep(700)

        val pid = client.shell("pidof screenrecord")
        if (pid.exitCode != 0 || pid.output.isBlank()) {
            throw IllegalStateException("录屏进程未能启动，可能被系统策略拦截")
        }

        recording = true
        recordStartedAt = System.currentTimeMillis()
        return mapOf("ok" to true, "maxSeconds" to RECORD_MAX_SECONDS)
    }

    /** 停止录制并取回 MP4。SIGINT 让 screenrecord 正常收尾、写好文件头。 */
    private fun doRecordStop(): Map<String, Any?> {
        if (!recording) throw IllegalStateException("当前没有在录制")
        val client = kadb ?: error("尚未连接设备")

        val diag = StringBuilder()
        val pid = client.shell("pidof screenrecord").output.trim()
        diag.append("pid=[$pid]\n")
        if (pid.isNotEmpty()) {
            // 逐个 kill -INT，部分 toybox 的 kill 不接受多个 pid
            pid.split(Regex("\\s+")).filter { it.isNotEmpty() }.forEach { p ->
                val r = client.shell("kill -INT $p")
                diag.append("kill -INT $p exit=${r.exitCode} ${r.output.take(80)}\n")
            }
        } else {
            diag.append("screenrecord 已自行退出\n")
        }

        // 等文件停止增长（screenrecord 写完 MP4 头需要一点时间）
        var lastSize = 0L
        var stableCount = 0
        repeat(40) {
            Thread.sleep(250)
            val size = client.shell("stat -c %s $RECORD_REMOTE")
                .output.trim().toLongOrNull() ?: 0L
            if (size > 0 && size == lastSize) {
                stableCount++
            } else {
                stableCount = 0
            }
            lastSize = size
            if (stableCount >= 3) return@repeat
        }
        diag.append("fileSize=$lastSize\n")

        val durationMs = System.currentTimeMillis() - recordStartedAt
        recording = false

        if (lastSize < 1024L) {
            // 文件根本没生成：把 screenrecord 的报错带回去，方便定位
            val tail = client.shell("cat /data/local/tmp/sb_record_error.log 2>/dev/null || true")
                .output.take(200)
            try { client.shell("rm -f $RECORD_REMOTE") } catch (_: Throwable) {}
            throw IllegalStateException(
                "录屏未生成文件（${lastSize} 字节）。电视端诊断：${diag}\n$tail"
            )
        }

        val dir = java.io.File(context.cacheDir, "records").apply { mkdirs() }
        val local = java.io.File(dir, "record_${System.currentTimeMillis()}.mp4")
        try {
            client.pull(local, RECORD_REMOTE)
        } finally {
            try {
                client.shell("rm -f $RECORD_REMOTE")
            } catch (_: Throwable) {
            }
        }

        if (!local.exists() || local.length() < 1024L) {
            throw IllegalStateException("录屏文件拉回后为空。诊断：$diag")
        }

        // 从 MP4 抽一帧做预览缩略图（复用已有的解码方法）
        var thumbnail = ""
        try {
            thumbnail = decodeVideoFrame(local.absolutePath)
        } catch (t: Throwable) {
            diag.append("thumbnail failed: ${t.message}\n")
        }

        return mapOf(
            "path" to local.absolutePath,
            "bytes" to local.length(),
            "durationMs" to durationMs,
            "thumbnail" to thumbnail,
            "diagnostics" to diag.toString(),
        )
    }

    // -------------------------------------------------------------------------
    // 电视画面推流（v0.18）：screenrecord 裸 H.264 字节流
    //
    // 走 exec: 服务而不是 shell: —— shell 通道带 PTY，二进制里的 0x0A
    // 会被改写成 0x0D 0x0A（截图走文件正是为此）；exec: 是原始字节通道。
    // screenrecord 单次最长 180 秒，到期自动续起；续起瞬间推流画面
    // 可能短暂停顿（新 SPS/PPS/IDR），属已知限制。
    // 无音频：screenrecord 不采集声音，界面会明示。
    // -------------------------------------------------------------------------

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        tvStreamSink = events
    }

    override fun onCancel(arguments: Any?) {
        tvStreamSink = null
    }

    private fun doTvStreamStart(bitRate: Int): Map<String, Any?> {
        val client = kadb ?: error("尚未连接设备")
        if (tvStreaming) throw IllegalStateException("电视推流已在进行")
        val probe = client.shell("which screenrecord")
        if (probe.exitCode != 0 || probe.output.isBlank()) {
            throw IllegalStateException("这台电视没有 screenrecord 命令，无法推流")
        }
        tvStreaming = true
        val rate = bitRate.coerceIn(500_000, 12_000_000)
        Thread({
            var failures = 0
            while (tvStreaming) {
                try {
                    val stream = client.open(
                        "exec:screenrecord --output-format=h264 --bit-rate $rate -"
                    )
                    tvStreamHandle = stream
                    val buffer = okio.Buffer()
                    var gotBytes = false
                    while (tvStreaming) {
                        val n = stream.source.read(buffer, 65536)
                        if (n == -1L) break
                        gotBytes = true
                        failures = 0
                        val bytes = buffer.readByteArray()
                        mainHandler.post { tvStreamSink?.success(bytes) }
                    }
                    try { stream.close() } catch (_: Throwable) {}
                    if (!gotBytes) {
                        failures++
                        if (failures >= 3) {
                            tvStreaming = false
                            mainHandler.post {
                                tvStreamSink?.error(
                                    "ADB_ERROR",
                                    "电视端 screenrecord 未能输出画面（可能被系统策略拦截或内容受保护）",
                                    null
                                )
                            }
                            break
                        }
                    }
                    // 180 秒到期或异常退出：短暂等待后续起
                    if (tvStreaming) Thread.sleep(500)
                } catch (t: Throwable) {
                    if (!tvStreaming) break
                    failures++
                    if (failures >= 3) {
                        tvStreaming = false
                        mainHandler.post {
                            tvStreamSink?.error(
                                "ADB_ERROR",
                                "电视画面流中断：${t.javaClass.simpleName}: ${t.message}",
                                null
                            )
                        }
                        break
                    }
                    try { Thread.sleep(1000) } catch (_: Throwable) {}
                }
            }
            tvStreamHandle = null
        }, "sb-tv-stream").apply { isDaemon = true }.start()
        return mapOf("ok" to true)
    }

    private fun doTvStreamStop(): Map<String, Any?> {
        tvStreaming = false
        try { tvStreamHandle?.close() } catch (_: Throwable) {}
        tvStreamHandle = null
        // 兜底杀掉电视端 screenrecord，避免它占着编码器
        try {
            val client = kadb
            if (client != null) {
                val pid = client.shell("pidof screenrecord").output.trim()
                pid.split(Regex("\\s+")).filter { it.isNotEmpty() }.forEach { p ->
                    try { client.shell("kill -INT $p") } catch (_: Throwable) {}
                }
            }
        } catch (_: Throwable) {}
        return mapOf("ok" to true)
    }

    /** 录屏环境诊断：把电视端 screenrecord 的可用性带回去 */
    private fun recordProbe(): Map<String, Any?> {
        val client = kadb ?: throw IllegalStateException("尚未连接设备")
        val lines = mutableListOf<String>()
        fun run(label: String, cmd: String) {
            try {
                val r = client.shell(cmd)
                lines.add("$label: exit=${r.exitCode}")
                val out = r.output.trim()
                if (out.isNotEmpty()) lines.add(out.take(400))
            } catch (t: Throwable) {
                lines.add("$label: ${t.javaClass.simpleName} ${t.message}")
            }
        }
        run("which", "which screenrecord")
        run("version", "screenrecord --version 2>&1 || true")
        run("tmp", "df -h /data/local/tmp 2>&1 || true")
        run("running", "pidof screenrecord || true")
        return mapOf("diagnostics" to lines.joinToString("\n"))
    }

    // -------------------------------------------------------------------------
    // 源流截图
    // -------------------------------------------------------------------------

    /**
     * 从一个本地视频文件（TS 分段）里取一帧。
     * 用系统 MediaMetadataRetriever，不引入 ffmpeg 一类的重依赖。
     */
    private fun decodeVideoFrame(path: String): String {
        val file = java.io.File(path)
        if (!file.exists() || file.length() == 0L) {
            throw IllegalStateException("分段文件不存在或为空")
        }

        val retriever = android.media.MediaMetadataRetriever()
        try {
            retriever.setDataSource(file.absolutePath)
            val bitmap = retriever.getFrameAtTime(
                -1L,
                android.media.MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
            ) ?: throw IllegalStateException("这个分段解不出画面（可能是加密或不支持的编码）")

            val out = java.io.File(
                java.io.File(context.cacheDir, "captures").apply { mkdirs() },
                "stream_frame_${System.currentTimeMillis()}.jpg",
            )
            java.io.FileOutputStream(out).use { stream ->
                bitmap.compress(android.graphics.Bitmap.CompressFormat.JPEG, 92, stream)
            }
            bitmap.recycle()
            return out.absolutePath
        } finally {
            try {
                retriever.release()
            } catch (_: Throwable) {
            }
        }
    }

    // -------------------------------------------------------------------------
    // 分享
    // -------------------------------------------------------------------------

    // 交给系统播放器全屏播放（不引入播放器库）
    private fun openFile(path: String) {
        val file = java.io.File(path)
        if (!file.exists()) throw IllegalStateException("文件不存在")

        val uri = androidx.core.content.FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            file,
        )
        val mime = when {
            path.endsWith(".mp4", true) -> "video/mp4"
            path.endsWith(".ts", true) -> "video/mp2t"
            else -> "image/*"
        }
        val intent = android.content.Intent(android.content.Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
    }

    private fun shareFile(path: String, text: String? = null) {
        shareToApp(path, text, null)
    }

    /// 分享到指定包名的 App；未安装或拉起失败则回退到通用分享面板。
    private fun shareToApp(path: String, text: String? = null, pkg: String? = null) {
        val file = java.io.File(path)
        if (!file.exists()) throw IllegalStateException("文件不存在")

        val uri = androidx.core.content.FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            file,
        )
        val mime = when {
            path.endsWith(".png", true) -> "image/png"
            path.endsWith(".jpg", true) || path.endsWith(".jpeg", true) -> "image/jpeg"
            path.endsWith(".webp", true) -> "image/webp"
            path.endsWith(".gif", true) -> "image/gif"
            path.endsWith(".mp4", true) -> "video/mp4"
            path.endsWith(".mov", true) -> "video/quicktime"
            path.endsWith(".mkv", true) -> "video/x-matroska"
            path.endsWith(".ts", true) -> "video/mp2t"
            else -> "*/*"
        }

        val base = android.content.Intent(android.content.Intent.ACTION_SEND).apply {
            type = mime
            putExtra(android.content.Intent.EXTRA_STREAM, uri)
            if (!text.isNullOrEmpty()) {
                putExtra(android.content.Intent.EXTRA_TEXT, text)
            }
            addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
            // ClipData 一并授权：部分 OEM/目标 App 只认 ClipData 里的 Uri，
            // 不带会出现系统面板能选、目标 App 读不到图。
            clipData = android.content.ClipData.newUri(
                context.contentResolver, file.name, uri
            )
        }

        var launched = false
        if (!pkg.isNullOrEmpty()) {
            try {
                val targeted = android.content.Intent(base).apply { setPackage(pkg) }
                // 确认该包确实能处理，避免 ActivityNotFound
                val resolve = context.packageManager.queryIntentActivities(
                    targeted, 0
                )
                if (resolve.isNotEmpty()) {
                    context.startActivity(targeted)
                    launched = true
                }
            } catch (_: Throwable) {}
        }
        if (!launched) {
            context.startActivity(
                android.content.Intent.createChooser(base, "分享").apply {
                    addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                    addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
            )
        }
    }

    private fun openUrl(url: String) {
        val intent = android.content.Intent(android.content.Intent.ACTION_VIEW).apply {
            data = android.net.Uri.parse(url)
            addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
    }

    // -------------------------------------------------------------------------
    // 自动更新
    // -------------------------------------------------------------------------

    private fun installApk(path: String) {
        val file = java.io.File(path)
        if (!file.exists() || file.length() == 0L) {
            throw IllegalStateException("安装包不存在或为空")
        }

        val uri = androidx.core.content.FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            file,
        )

        val intent = android.content.Intent(android.content.Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
    }
}
