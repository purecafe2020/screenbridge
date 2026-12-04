package io.screenbridge.screenbridge_mobile.adb

import android.content.Context
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import com.flyfishxu.kadb.Kadb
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
class AdbBridge(private val context: Context) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "io.screenbridge/adb"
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
}
