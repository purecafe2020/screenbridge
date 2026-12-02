package io.screenbridge.screenbridge_mobile.adb

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build

/**
 * 用系统 NsdManager 发现 ADB 无线调试端点。
 *
 * 为什么不用 Kadb 自带的 kadb-mdns：该 artifact 并未发布到 Maven Central（2.1.5 返回 404），
 * 而它本身只是对 NsdManager 的一层薄封装，自己写反而少一个依赖、也可控。
 *
 * 注意 ADB 的两类端点端口不同：
 * - `_adb-tls-pairing._tcp` 只用于首次配对（终端显示配对码）
 * - `_adb-tls-connect._tcp` 才是后续真正连接的端口
 * 混用会一直连不上，这是很常见的坑。
 *
 * 本类全部操作都是 best-effort：任何异常都吞掉，绝不影响手动输入 IP 的主路径。
 */
class NsdDiscovery(private val context: Context) {

    data class Endpoint(
        val name: String,
        val host: String,
        val port: Int,
        val kind: String,
        val serviceType: String,
    )

    companion object {
        private const val TYPE_PAIRING = "_adb-tls-pairing._tcp."
        private const val TYPE_CONNECT = "_adb-tls-connect._tcp."
        private const val TYPE_LEGACY = "_adb._tcp."
    }

    private val nsd: NsdManager? =
        context.applicationContext.getSystemService(Context.NSD_SERVICE) as? NsdManager

    private val endpoints = LinkedHashMap<String, Endpoint>()
    private val listeners = ArrayList<NsdManager.DiscoveryListener>()

    @Volatile
    private var running = false

    fun start() {
        if (running) return
        if (nsd == null) return
        running = true
        listOf(TYPE_PAIRING, TYPE_CONNECT, TYPE_LEGACY).forEach { startType(it) }
    }

    private fun startType(type: String) {
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String?) {}

            override fun onServiceFound(info: NsdServiceInfo?) {
                if (info == null) return
                resolve(info, kindOf(type))
            }

            override fun onServiceLost(info: NsdServiceInfo?) {
                // onServiceLost 不带 host/port，无法精确移除；重扫一次即可
            }

            override fun onDiscoveryStopped(serviceType: String?) {}

            override fun onStartDiscoveryFailed(serviceType: String?, errorCode: Int) {}

            override fun onStopDiscoveryFailed(serviceType: String?, errorCode: Int) {}
        }

        try {
            nsd?.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, listener)
            listeners.add(listener)
        } catch (_: Throwable) {
            // 某些机型对多路发现有限制，忽略即可
        }
    }

    private fun kindOf(type: String): String =
        if (type.startsWith("_adb-tls-pairing")) "pair" else "connect"

    private fun resolve(info: NsdServiceInfo, kind: String) {
        val manager = nsd ?: return

        if (Build.VERSION.SDK_INT >= 34) {
            // Android 14 起 resolveService 已废弃，改用 ServiceInfoCallback
            try {
                val callback = object : NsdManager.ServiceInfoCallback {
                    override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {}

                    override fun onServiceUpdated(serviceInfo: NsdServiceInfo) {
                        add(serviceInfo, kind)
                        try {
                            manager.unregisterServiceInfoCallback(this)
                        } catch (_: Throwable) {
                        }
                    }

                    override fun onServiceLost() {}

                    override fun onServiceInfoCallbackUnregistered() {}
                }
                manager.registerServiceInfoCallback(info, context.mainExecutor, callback)
            } catch (_: Throwable) {
            }
        } else {
            @Suppress("DEPRECATION")
            try {
                manager.resolveService(info, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(serviceInfo: NsdServiceInfo?, errorCode: Int) {}

                    override fun onServiceResolved(serviceInfo: NsdServiceInfo?) {
                        if (serviceInfo != null) add(serviceInfo, kind)
                    }
                })
            } catch (_: Throwable) {
            }
        }
    }

    private fun add(info: NsdServiceInfo, kind: String) {
        val host = extractHost(info) ?: return
        val port = info.port
        if (port <= 0) return

        val key = "$kind|$host|$port"
        synchronized(endpoints) {
            endpoints[key] = Endpoint(
                name = info.serviceName ?: "",
                host = host,
                port = port,
                kind = kind,
                serviceType = info.serviceType ?: "",
            )
        }
    }

    private fun extractHost(info: NsdServiceInfo): String? {
        return if (Build.VERSION.SDK_INT >= 34) {
            val addresses = info.hostAddresses.orEmpty()
            // mDNS 记录常常同时带 IPv4 和 IPv6。取到 fe80:: 这种链路本地地址
            // 会直接连不上（还可能需要 zone index），所以一律优先 IPv4。
            val ipv4 = addresses.firstOrNull { it.hostAddress?.contains('.') == true }
            val picked = ipv4 ?: addresses.firstOrNull()
            picked?.hostAddress?.substringBefore('%')
        } else {
            @Suppress("DEPRECATION")
            info.host?.hostAddress?.substringBefore('%')
        }
    }

    fun snapshot(): List<Endpoint> = synchronized(endpoints) { endpoints.values.toList() }

    fun stop() {
        running = false
        listeners.forEach { listener ->
            try {
                nsd?.stopServiceDiscovery(listener)
            } catch (_: Throwable) {
            }
        }
        listeners.clear()
        synchronized(endpoints) { endpoints.clear() }
    }
}
