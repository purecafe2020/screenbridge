package io.screenbridge.host

import fi.iki.elonen.NanoHTTPD
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.InputStream
import java.util.concurrent.atomic.AtomicInteger

/**
 * HTTP 服务，实现 Protocol v1。
 *
 * 路由与字段严格对齐 packages/protocol/protocol.json。
 */
class HostServer(
    private val deviceId: String,
    private val deviceName: String,
    private val displayWidth: Int,
    private val displayHeight: Int,
    private val pinProvider: () -> String,
    private val capturerProvider: () -> ScreenCapturer?,
    private val onPairSuccess: () -> Unit = {},
) : NanoHTTPD(Protocol.HTTP_PORT) {

    private val streamSeq = AtomicInteger(0)

    override fun serve(session: IHTTPSession): Response {
        if (session.method == Method.OPTIONS) {
            val preflight = newFixedLengthResponse(Response.Status.NO_CONTENT, "text/plain", "")
            preflight.addHeader("Access-Control-Allow-Origin", "*")
            preflight.addHeader("Access-Control-Allow-Headers", "*")
            return preflight
        }

        val response = try {
            when (session.uri) {
                Protocol.PATH_INFO -> handleInfo()
                Protocol.PATH_PAIR -> handlePair(session)
                Protocol.PATH_FRAME -> handleFrame(session)
                Protocol.PATH_STREAM -> handleStream(session)
                Protocol.PATH_RECORD_START,
                Protocol.PATH_RECORD_STOP,
                -> error(Response.Status.NOT_IMPLEMENTED, Protocol.Codes.UNSUPPORTED, "M2 能力，尚未实现")

                "/" -> newFixedLengthResponse(
                    Response.Status.OK,
                    "text/plain",
                    "ScreenBridge Host v${Protocol.VERSION}\n" +
                        "GET /v1/info  POST /v1/pair  GET /v1/frame  GET /v1/stream.mjpg\n",
                )

                else -> error(Response.Status.NOT_FOUND, Protocol.Codes.BAD_REQUEST, "未知路径")
            }
        } catch (t: Throwable) {
            error(Response.Status.INTERNAL_ERROR, Protocol.Codes.INTERNAL, t.message ?: "内部错误")
        }

        response.addHeader("Access-Control-Allow-Origin", "*")
        return response
    }

    // -------------------------------------------------------------------------
    // /v1/info
    // -------------------------------------------------------------------------

    private fun handleInfo(): Response {
        val monitors = JSONArray().put(
            JSONObject()
                .put("id", 0)
                .put("label", "主屏")
                .put("width", displayWidth)
                .put("height", displayHeight)
                .put("scale", 1.0)
        )
        val caps = JSONArray().put(Protocol.Caps.SHOT).put(Protocol.Caps.MJPEG)

        val body = JSONObject()
            .put("id", deviceId)
            .put("name", deviceName)
            .put("protocol", Protocol.VERSION)
            .put("appVersion", "0.1.0")
            .put("caps", caps)
            .put("pairRequired", true)
            .put("tls", false)
            .put("monitors", monitors)

        return json(Response.Status.OK, body)
    }

    // -------------------------------------------------------------------------
    // /v1/pair
    // -------------------------------------------------------------------------

    private fun handlePair(session: IHTTPSession): Response {
        if (session.method != Method.POST) {
            return error(Response.Status.METHOD_NOT_ALLOWED, Protocol.Codes.BAD_REQUEST, "请使用 POST")
        }

        val remaining = TokenStore.lockRemainingSeconds()
        if (remaining > 0) {
            return error(
                Response.Status.FORBIDDEN,
                Protocol.Codes.PIN_LOCKED,
                "错误次数过多，请 $remaining 秒后重试",
            )
        }

        val body = readBody(session)
            ?: return error(Response.Status.BAD_REQUEST, Protocol.Codes.BAD_REQUEST, "请求体不是合法 JSON")

        val pin = body.optString("pin", "").trim()
        if (pin.isEmpty()) {
            return error(Response.Status.BAD_REQUEST, Protocol.Codes.PIN_REQUIRED, "请提供 PIN")
        }

        if (pin != pinProvider()) {
            val locked = TokenStore.onPinFailure()
            return if (locked) {
                error(Response.Status.FORBIDDEN, Protocol.Codes.PIN_LOCKED, "错误次数过多，锁定 5 分钟")
            } else {
                error(Response.Status.UNAUTHORIZED, Protocol.Codes.PIN_MISMATCH, "PIN 不正确")
            }
        }

        TokenStore.onPinSuccess()
        onPairSuccess()

        val token = TokenStore.issue()
        val clientName = body.optJSONObject("client")?.optString("name") ?: ""

        val resp = JSONObject()
            .put("token", token)
            .put("expiresIn", 86400)
            .put("hostPub", "")
            .put("fingerprint", "m0-" + deviceId)

        android.util.Log.i("ScreenBridge", "配对成功: $clientName")
        return json(Response.Status.OK, resp)
    }

    // -------------------------------------------------------------------------
    // /v1/frame
    // -------------------------------------------------------------------------

    private fun handleFrame(session: IHTTPSession): Response {
        if (!authorized(session)) {
            return error(Response.Status.UNAUTHORIZED, Protocol.Codes.TOKEN_INVALID, "令牌无效或已过期")
        }

        val monitor = session.parms["monitor"]?.toIntOrNull() ?: 0
        if (monitor != 0) {
            return error(Response.Status.NOT_FOUND, Protocol.Codes.MONITOR_NOT_FOUND, "显示器 id 不存在")
        }

        val format = (session.parms["format"] ?: "png").lowercase()
        if (format != "png" && format != "jpeg") {
            return error(Response.Status.BAD_REQUEST, Protocol.Codes.BAD_REQUEST, "format 只能是 png 或 jpeg")
        }
        val quality = session.parms["quality"]?.toIntOrNull() ?: 85
        val scale = (session.parms["scale"]?.toFloatOrNull() ?: 1f).coerceIn(0.1f, 1f)

        val capturer = capturerProvider()
            ?: return error(Response.Status.SERVICE_UNAVAILABLE, Protocol.Codes.NO_CAPTURE, "尚未获得录屏授权")

        val ts = System.currentTimeMillis()
        val bytes = capturer.grabFrame(format, quality, scale)
            ?: return error(Response.Status.SERVICE_UNAVAILABLE, Protocol.Codes.NO_CAPTURE, "暂时取不到画面")

        val mime = if (format == "png") "image/png" else "image/jpeg"
        val response = newFixedLengthResponse(
            Response.Status.OK,
            mime,
            ByteArrayInputStream(bytes),
            bytes.size.toLong(),
        )
        response.addHeader("X-SB-Width", (displayWidth * scale).toInt().toString())
        response.addHeader("X-SB-Height", (displayHeight * scale).toInt().toString())
        response.addHeader("X-SB-Ts", ts.toString())
        response.addHeader("X-SB-Seq", streamSeq.incrementAndGet().toString())
        return response
    }

    // -------------------------------------------------------------------------
    // /v1/stream.mjpg
    // -------------------------------------------------------------------------

    private fun handleStream(session: IHTTPSession): Response {
        if (!authorized(session)) {
            return error(Response.Status.UNAUTHORIZED, Protocol.Codes.TOKEN_INVALID, "令牌无效或已过期")
        }

        val capturer = capturerProvider()
            ?: return error(Response.Status.SERVICE_UNAVAILABLE, Protocol.Codes.NO_CAPTURE, "尚未获得录屏授权")

        val fps = (session.parms["fps"]?.toIntOrNull() ?: 30).coerceIn(1, 60)
        val quality = (session.parms["quality"]?.toIntOrNull() ?: 80).coerceIn(1, 100)
        val scale = (session.parms["scale"]?.toFloatOrNull() ?: 1f).coerceIn(0.1f, 1f)

        val stream: InputStream = MjpegInputStream(capturer, fps, quality, scale, streamSeq)
        return newChunkedResponse(
            Response.Status.OK,
            "multipart/x-mixed-replace; boundary=${Protocol.MJPEG_BOUNDARY}",
            stream,
        )
    }

    // -------------------------------------------------------------------------
    // 工具
    // -------------------------------------------------------------------------

    private fun authorized(session: IHTTPSession): Boolean {
        val header = session.headers["authorization"] ?: return false
        if (!header.startsWith("Bearer ", ignoreCase = true)) return false
        return TokenStore.isValid(header.substring(7).trim())
    }

    private fun readBody(session: IHTTPSession): JSONObject? {
        return try {
            val map = HashMap<String, String>()
            session.parseBody(map)
            val raw = map["postData"] ?: return JSONObject()
            JSONObject(raw)
        } catch (_: Throwable) {
            null
        }
    }

    private fun json(status: Response.Status, body: JSONObject): Response =
        newFixedLengthResponse(status, "application/json; charset=utf-8", body.toString())

    private fun error(status: Response.Status, code: String, message: String): Response {
        val body = JSONObject().put(
            "error",
            JSONObject().put("code", code).put("message", message),
        )
        return newFixedLengthResponse(status, "application/json; charset=utf-8", body.toString())
    }

    // -------------------------------------------------------------------------
    // MJPEG 流
    // -------------------------------------------------------------------------

    /**
     * 按需生成帧的 InputStream，交给 NanoHTTPD 的 chunked 传输。
     *
     * 不使用「预先生成一堆帧塞进内存」：1080p JPEG 一帧约 200KB，
     * 预缓冲几十帧立刻就是几十 MB，长时间预览必 OOM。
     */
    private class MjpegInputStream(
        private val capturer: ScreenCapturer,
        private val fps: Int,
        private val quality: Int,
        private val scale: Float,
        private val seq: AtomicInteger,
    ) : InputStream() {

        private var buf = ByteArray(0)
        private var pos = 0
        private var lastAt = 0L

        @Volatile
        private var stopped = false

        private fun ensureData(): Boolean {
            while (!stopped) {
                val interval = 1000L / fps
                val wait = interval - (System.currentTimeMillis() - lastAt)
                if (wait > 0) {
                    try {
                        Thread.sleep(wait)
                    } catch (_: InterruptedException) {
                        return false
                    }
                }
                lastAt = System.currentTimeMillis()

                val ts = System.currentTimeMillis()
                val frame = capturer.grabFrame("jpeg", quality, scale, 2000L)
                if (frame == null) {
                    // 还没出帧，稍后重试而不是直接断开
                    try {
                        Thread.sleep(30)
                    } catch (_: InterruptedException) {
                        return false
                    }
                    continue
                }

                val header = buildString {
                    append("--").append(Protocol.MJPEG_BOUNDARY).append("\r\n")
                    append("Content-Type: image/jpeg\r\n")
                    append("Content-Length: ").append(frame.size).append("\r\n")
                    append("X-SB-Ts: ").append(ts).append("\r\n")
                    append("X-SB-Seq: ").append(seq.incrementAndGet()).append("\r\n")
                    append("\r\n")
                }.toByteArray(Charsets.US_ASCII)

                val trailer = "\r\n".toByteArray(Charsets.US_ASCII)
                val merged = ByteArray(header.size + frame.size + trailer.size)
                System.arraycopy(header, 0, merged, 0, header.size)
                System.arraycopy(frame, 0, merged, header.size, frame.size)
                System.arraycopy(trailer, 0, merged, header.size + frame.size, trailer.size)

                buf = merged
                pos = 0
                return true
            }
            return false
        }

        override fun read(): Int {
            if (pos >= buf.size && !ensureData()) return -1
            return buf[pos++].toInt() and 0xFF
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (len == 0) return 0
            if (pos >= buf.size && !ensureData()) return -1
            val n = minOf(len, buf.size - pos)
            System.arraycopy(buf, pos, b, off, n)
            pos += n
            return n
        }

        override fun close() {
            stopped = true
            super.close()
        }
    }
}
