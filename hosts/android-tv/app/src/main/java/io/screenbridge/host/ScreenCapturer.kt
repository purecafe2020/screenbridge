package io.screenbridge.host

import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.projection.MediaProjection
import java.io.ByteArrayOutputStream

/**
 * 抓帧引擎：MediaProjection → VirtualDisplay → ImageReader → Bitmap → PNG/JPEG。
 *
 * 关键实现细节（踩过的坑）：
 * 1. ImageReader 的 rowStride 通常大于 width * 4，正确做法是按 rowStride 创建位图再裁切，
 *    否则图像会斜切。
 * 2. 必须 acquireLatestImage（而非 acquireNextImage），否则帧队列积压会让 VirtualDisplay 停止出帧。
 * 3. 每次只保留一张 Bitmap，处理完立刻 recycle，否则长时间录屏必然 OOM。
 * 4. 刚创建 VirtualDisplay 的前几十毫秒没有帧，需要带超时的重试，不能取到 null 就返回。
 */
class ScreenCapturer(
    private val projection: MediaProjection,
    private val width: Int,
    private val height: Int,
    private val densityDpi: Int,
) {
    private val reader: ImageReader =
        ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 3)

    private var virtualDisplay: VirtualDisplay? =
        projection.createVirtualDisplay(
            "ScreenBridgeCapture",
            width,
            height,
            densityDpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            reader.surface,
            null,
            null,
        )

    @Volatile
    private var released = false

    /**
     * 抓一帧并编码。
     *
     * @param format "png" | "jpeg"
     * @param quality JPEG 质量 1-100（PNG 忽略）
     * @param scale 0.1-1.0 缩放
     * @param waitMs 等待首帧的最长时间
     */
    @Synchronized
    fun grabFrame(
        format: String,
        quality: Int,
        scale: Float,
        waitMs: Long = 1500L,
    ): ByteArray? {
        if (released) return null

        val image = acquireWithTimeout(waitMs) ?: return null
        try {
            val bitmap = imageToBitmap(image) ?: return null
            return try {
                val scaled = scaleBitmap(bitmap, scale)
                val out = ByteArrayOutputStream(256 * 1024)
                if (format == "png") {
                    scaled.compress(Bitmap.CompressFormat.PNG, 100, out)
                } else {
                    scaled.compress(
                        Bitmap.CompressFormat.JPEG,
                        quality.coerceIn(1, 100),
                        out,
                    )
                }
                out.toByteArray()
            } finally {
                bitmap.recycle()
            }
        } finally {
            image.close()
        }
    }

    private fun acquireWithTimeout(waitMs: Long): Image? {
        val deadline = System.currentTimeMillis() + waitMs
        while (!released) {
            val image = reader.acquireLatestImage()
            if (image != null) return image
            if (System.currentTimeMillis() > deadline) return null
            try {
                Thread.sleep(8)
            } catch (_: InterruptedException) {
                return null
            }
        }
        return null
    }

    private fun imageToBitmap(image: Image): Bitmap? {
        val plane = image.planes.firstOrNull() ?: return null
        val buffer = plane.buffer
        val pixelStride = plane.pixelStride
        val rowStride = plane.rowStride

        val rowPadding = rowStride - pixelStride * width
        val paddedWidth = width + rowPadding / pixelStride

        var bitmap = Bitmap.createBitmap(paddedWidth, height, Bitmap.Config.ARGB_8888)
        buffer.rewind()
        bitmap.copyPixelsFromBuffer(buffer)

        if (paddedWidth != width) {
            val cropped = Bitmap.createBitmap(bitmap, 0, 0, width, height)
            if (cropped !== bitmap) bitmap.recycle()
            bitmap = cropped
        }
        return bitmap
    }

    private fun scaleBitmap(src: Bitmap, scale: Float): Bitmap {
        if (scale >= 0.999f) return src
        val w = (width * scale).toInt().coerceAtLeast(1)
        val h = (height * scale).toInt().coerceAtLeast(1)
        val scaled = Bitmap.createScaledBitmap(src, w, h, true)
        return scaled
    }

    @Synchronized
    fun release() {
        if (released) return
        released = true
        try {
            virtualDisplay?.release()
        } catch (_: Throwable) {
        }
        virtualDisplay = null
        try {
            reader.close()
        } catch (_: Throwable) {
        }
    }
}
