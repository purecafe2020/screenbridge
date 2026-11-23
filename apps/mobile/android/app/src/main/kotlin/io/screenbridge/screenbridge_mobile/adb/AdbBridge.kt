package io.screenbridge.screenbridge_mobile.adb

import android.content.Context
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
                val message = t.message ?: t.javaClass.simpleName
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
        val port = call.argument<Int>("port") ?: error("缺少 port")

        doDisconnect()

        val client = Kadb.create(host, port)
        kadb = client
        connectedHost = host
        connectedPort = port

        // 用一条最轻的 shell 命令验证连接真的可用（未授权设备会在这一步失败）
        val response = client.shell("getprop ro.product.model")
        if (response.exitCode != 0) {
            doDisconnect()
            throw IllegalStateException(
                "设备拒绝连接（可能未在电视上点「允许调试」）: ${response.output.trim()}"
            )
        }

        return mapOf(
            "host" to host,
            "port" to port,
            "model" to response.output.trim(),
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

        return mapOf(
            "path" to local.absolutePath,
            "bytes" to local.length(),
            "elapsedMs" to (System.currentTimeMillis() - started),
        )
    }
}
