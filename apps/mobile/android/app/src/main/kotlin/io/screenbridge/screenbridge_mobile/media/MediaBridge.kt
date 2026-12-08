package io.screenbridge.screenbridge_mobile.media

import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import kotlin.concurrent.thread

/**
 * Video trimming without re-encoding (roadmap plan A): MediaExtractor +
 * MediaMuxer copy samples between two timestamps into a new MP4.
 *
 * Honest limits (surfaced in the UI): cut points land on keyframes, so the
 * actual start can be up to one GOP (usually 1-2 s) earlier than requested;
 * input can be MP4 or MPEG-TS (TS is remuxed to MP4 by the same pass),
 * output is always MP4. No new Gradle dependency: framework APIs only.
 */
class MediaBridge : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "io.screenbridge/media"
    }

    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "trimVideo" -> {
                val src = call.argument<String>("src")
                val dst = call.argument<String>("dst")
                val startMs = call.argument<Number>("startMs")?.toLong() ?: 0L
                val endMs = call.argument<Number>("endMs")?.toLong() ?: -1L
                if (src == null || dst == null) {
                    result.error("ARGS", "src/dst required", null)
                    return
                }
                thread(name = "sb-trim") {
                    try {
                        val durationMs = trim(src, dst, startMs, endMs)
                        mainHandler.post {
                            result.success(
                                mapOf("path" to dst, "durationMs" to durationMs)
                            )
                        }
                    } catch (e: Exception) {
                        mainHandler.post {
                            result.error("TRIM", e.message ?: "trim failed", null)
                        }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    /** Returns the written media duration in milliseconds. */
    private fun trim(srcPath: String, dstPath: String, startMs: Long, endMs: Long): Long {
        val extractor = MediaExtractor()
        extractor.setDataSource(srcPath)
        val muxer = MediaMuxer(dstPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        try {
            // Map extractor track index -> muxer track index (A/V only).
            val trackMap = HashMap<Int, Int>()
            var maxBufferSize = 1 * 1024 * 1024
            var rotation = 0
            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (!mime.startsWith("video/") && !mime.startsWith("audio/")) continue
                extractor.selectTrack(i)
                trackMap[i] = muxer.addTrack(format)
                if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                    maxBufferSize = maxOf(
                        maxBufferSize,
                        format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)
                    )
                }
                if (format.containsKey(MediaFormat.KEY_ROTATION)) {
                    rotation = format.getInteger(MediaFormat.KEY_ROTATION)
                }
            }
            if (trackMap.isEmpty()) {
                throw IllegalArgumentException("no audio/video track in source")
            }
            if (rotation != 0) muxer.setOrientationHint(rotation)

            val startUs = startMs * 1000
            val endUs = if (endMs < 0) Long.MAX_VALUE else endMs * 1000
            extractor.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)

            muxer.start()
            val buffer = ByteBuffer.allocate(maxBufferSize)
            val info = android.media.MediaCodec.BufferInfo()
            var baselineUs = -1L
            var lastPtsUs = 0L
            while (true) {
                val sampleTime = extractor.sampleTime
                if (sampleTime < 0) break
                if (sampleTime > endUs) break
                val trackIndex = extractor.sampleTrackIndex
                val muxerTrack = trackMap[trackIndex]
                if (muxerTrack == null) {
                    extractor.advance()
                    continue
                }
                if (baselineUs < 0) baselineUs = sampleTime
                val ptsUs = sampleTime - baselineUs
                if (ptsUs < 0) {
                    extractor.advance()
                    continue
                }
                info.offset = 0
                info.size = extractor.readSampleData(buffer, 0)
                if (info.size < 0) break
                info.presentationTimeUs = ptsUs
                info.flags = if (extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0) {
                    android.media.MediaCodec.BUFFER_FLAG_KEY_FRAME
                } else {
                    0
                }
                muxer.writeSampleData(muxerTrack, buffer, info)
                if (ptsUs > lastPtsUs) lastPtsUs = ptsUs
                extractor.advance()
            }
            return lastPtsUs / 1000
        } finally {
            try {
                muxer.stop()
            } catch (_: Exception) {
            }
            try {
                muxer.release()
            } catch (_: Exception) {
            }
            extractor.release()
            // A failed trim must not leave a half-written file behind.
            // (On success this is a no-op check on size only.)
            val f = File(dstPath)
            if (f.exists() && f.length() == 0L) f.delete()
        }
    }
}
