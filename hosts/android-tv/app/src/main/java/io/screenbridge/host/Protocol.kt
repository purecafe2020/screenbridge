package io.screenbridge.host

/**
 * Protocol v1 常量。
 *
 * 单一真源是仓库根目录的 packages/protocol/protocol.json，本文件是其 Kotlin 镜像。
 * 改动必须同步，否则 CI 的契约测试会失败。
 */
object Protocol {
    const val VERSION = 1
    const val DISCOVERY_PORT = 41234
    const val HTTP_PORT = 8710
    const val MJPEG_BOUNDARY = "sbframe"

    const val PATH_INFO = "/v1/info"
    const val PATH_PAIR = "/v1/pair"
    const val PATH_FRAME = "/v1/frame"
    const val PATH_STREAM = "/v1/stream.mjpg"
    const val PATH_RECORD_START = "/v1/record/start"
    const val PATH_RECORD_STOP = "/v1/record/stop"

    object Caps {
        const val SHOT = "shot"
        const val MJPEG = "mjpeg"
    }

    object Codes {
        const val PIN_REQUIRED = "PIN_REQUIRED"
        const val PIN_MISMATCH = "PIN_MISMATCH"
        const val PIN_LOCKED = "PIN_LOCKED"
        const val TOKEN_INVALID = "TOKEN_INVALID"
        const val NO_CAPTURE = "NO_CAPTURE"
        const val MONITOR_NOT_FOUND = "MONITOR_NOT_FOUND"
        const val BAD_REQUEST = "BAD_REQUEST"
        const val UNSUPPORTED = "UNSUPPORTED"
        const val INTERNAL = "INTERNAL"
    }
}
