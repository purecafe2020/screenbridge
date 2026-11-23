package io.screenbridge.host

import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap

/**
 * 会话令牌与 PIN 失败锁定。
 *
 * M0 实现：进程内随机令牌，重启即全部失效。
 * M1 会替换为 X25519 长期密钥 + TLS 指纹固定，届时本类会被替换。
 */
object TokenStore {
    private const val TTL_MS = 24L * 60 * 60 * 1000
    private const val MAX_FAILURES = 5
    private const val LOCK_MS = 5L * 60 * 1000

    private val tokens = ConcurrentHashMap<String, Long>()
    private val random = SecureRandom()

    private var failures = 0
    private var lockedUntil = 0L

    @Synchronized
    fun issue(): String {
        prune()
        val bytes = ByteArray(32)
        random.nextBytes(bytes)
        val token = buildString(bytes.size * 2) {
            for (b in bytes) {
                val v = b.toInt() and 0xFF
                append(HEX[v ushr 4])
                append(HEX[v and 0x0F])
            }
        }
        tokens[token] = System.currentTimeMillis() + TTL_MS
        return token
    }

    fun isValid(token: String?): Boolean {
        if (token.isNullOrEmpty()) return false
        val exp = tokens[token] ?: return false
        if (System.currentTimeMillis() > exp) {
            tokens.remove(token)
            return false
        }
        return true
    }

    /** 返回剩余锁定秒数；0 表示未锁定。 */
    @Synchronized
    fun lockRemainingSeconds(): Long {
        if (lockedUntil == 0L) return 0
        val left = lockedUntil - System.currentTimeMillis()
        if (left <= 0) {
            lockedUntil = 0
            return 0
        }
        return left / 1000 + 1
    }

    /** @return true 表示本次失败触发了锁定 */
    @Synchronized
    fun onPinFailure(): Boolean {
        failures++
        if (failures >= MAX_FAILURES) {
            failures = 0
            lockedUntil = System.currentTimeMillis() + LOCK_MS
            return true
        }
        return false
    }

    @Synchronized
    fun onPinSuccess() {
        failures = 0
        lockedUntil = 0
    }

    fun revokeAll() = tokens.clear()

    private fun prune() {
        val now = System.currentTimeMillis()
        val it = tokens.entries.iterator()
        while (it.hasNext()) {
            if (it.next().value < now) it.remove()
        }
    }

    private val HEX = "0123456789abcdef".toCharArray()
}
