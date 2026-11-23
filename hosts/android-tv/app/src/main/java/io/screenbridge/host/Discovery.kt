package io.screenbridge.host

import android.content.Context
import android.net.wifi.WifiManager
import org.json.JSONArray
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface

/**
 * UDP 广播发现。
 *
 * 之所以不用 mDNS：很多家用路由器与企业网会屏蔽 mDNS 组播，而 UDP 广播实现只有几十行、
 * 可测性好。协议里已经预留了 mDNS 作为 M1 的增强，两条路都会留。
 */
class Discovery(
    private val deviceId: String,
    private val deviceName: String,
    private val httpPort: Int,
) {
    @Volatile
    private var running = false

    private var sender: DatagramSocket? = null
    private var receiver: DatagramSocket? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var threads = mutableListOf<Thread>()

    var localIp: String = "0.0.0.0"
        private set

    fun start(context: Context) {
        if (running) return
        running = true
        localIp = detectLocalIp()

        // 部分 ROM 会丢弃收到的广播，需要持有多播锁
        try {
            val wifi = context.applicationContext
                .getSystemService(Context.WIFI_SERVICE) as? WifiManager
            multicastLock = wifi?.createMulticastLock("screenbridge")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (_: Throwable) {
        }

        try {
            sender = DatagramSocket().apply { broadcast = true }
        } catch (_: Throwable) {
        }

        try {
            receiver = DatagramSocket(null).apply {
                reuseAddress = true
                broadcast = true
                bind(InetSocketAddress(Protocol.DISCOVERY_PORT))
            }
        } catch (_: Throwable) {
            receiver = null
        }

        threads += Thread { announceLoop() }.apply { isDaemon = true; start() }
        receiver?.let { sock ->
            threads += Thread { probeLoop(sock) }.apply { isDaemon = true; start() }
        }
    }

    private fun announceLoop() {
        val payload = announceJson().toByteArray(Charsets.UTF_8)
        var target: InetAddress? = null
        try {
            target = InetAddress.getByName("255.255.255.255")
        } catch (_: Throwable) {
        }

        while (running) {
            try {
                val t = target ?: continue
                sender?.send(DatagramPacket(payload, payload.size, t, Protocol.DISCOVERY_PORT))
            } catch (_: Throwable) {
            }
            try {
                Thread.sleep(2000)
            } catch (_: InterruptedException) {
                break
            }
        }
    }

    private fun probeLoop(sock: DatagramSocket) {
        val buf = ByteArray(1024)
        while (running) {
            try {
                val packet = DatagramPacket(buf, buf.size)
                sock.receive(packet)
                val text = String(packet.data, 0, packet.length, Charsets.UTF_8)
                val json = JSONObject(text)
                if (json.optInt("sb", 0) == 1 && json.optString("q") == "discover") {
                    val reply = announceJson().toByteArray(Charsets.UTF_8)
                    sender?.send(
                        DatagramPacket(reply, reply.size, packet.address, packet.port)
                    )
                }
            } catch (_: Throwable) {
                if (!running) break
            }
        }
    }

    private fun announceJson(): String {
        val caps = JSONArray().put(Protocol.Caps.SHOT).put(Protocol.Caps.MJPEG)
        return JSONObject()
            .put("sb", 1)
            .put("v", Protocol.VERSION)
            .put("id", deviceId)
            .put("name", deviceName)
            .put("host", localIp)
            .put("port", httpPort)
            .put("caps", caps)
            .put("pairRequired", true)
            .put("tls", false)
            .toString()
    }

    fun stop() {
        running = false
        try {
            sender?.close()
        } catch (_: Throwable) {
        }
        try {
            receiver?.close()
        } catch (_: Throwable) {
        }
        try {
            multicastLock?.release()
        } catch (_: Throwable) {
        }
        sender = null
        receiver = null
        multicastLock = null
    }

    companion object {
        /** 虚拟网卡名特征：它们也在 192.168 段，选中了手机就连不上。 */
        private val VIRTUAL_IFACE = Regex(
            "vEthernet|Hyper-V|WSL|VMware|VirtualBox|Loopback|TAP|Tailscale|ZeroTier|Docker",
            RegexOption.IGNORE_CASE,
        )

        fun detectLocalIp(): String {
            val real = mutableListOf<String>()
            val virtual = mutableListOf<String>()
            try {
                val ifaces = NetworkInterface.getNetworkInterfaces() ?: return "0.0.0.0"
                for (iface in ifaces) {
                    if (!iface.isUp || iface.isLoopback) continue
                    val isVirtual = VIRTUAL_IFACE.containsMatchIn(iface.name ?: "")
                    for (addr in iface.inetAddresses) {
                        val ip = addr.hostAddress ?: continue
                        if (!addr.isSiteLocalAddress) continue
                        if (ip.contains(':')) continue
                        if (isVirtual) virtual.add(ip) else real.add(ip)
                    }
                }
            } catch (_: Throwable) {
            }
            return real.firstOrNull() ?: virtual.firstOrNull() ?: "0.0.0.0"
        }
    }
}
