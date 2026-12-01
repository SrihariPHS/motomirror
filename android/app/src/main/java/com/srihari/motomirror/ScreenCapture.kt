package com.srihari.motomirror

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Handler
import android.os.Looper
import android.util.DisplayMetrics
import android.view.Surface
import android.view.WindowManager
import java.io.ByteArrayOutputStream

/**
 * MediaProjection holder (PLAN §2.2).
 *
 * One grant covers many mirror sessions until the service is killed or the
 * phone reboots: the service holds the MediaProjection for its lifetime.
 * The consent dialog (createScreenCaptureIntent → "Start now") appears once
 * per capture session, not per mirror.
 */
class ScreenCapture(private val context: Context) {
    private val projectionManager =
        context.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager

    var projection: MediaProjection? = null
        private set
    val hasConsent: Boolean get() = projection != null

    fun createIntent(): Intent = projectionManager.createScreenCaptureIntent()

    fun onActivityResult(resultCode: Int, data: Intent?) {
        if (resultCode != Activity.RESULT_OK || data == null) return
        try { projection = projectionManager.getMediaProjection(resultCode, data) } catch (_: Exception) { projection = null }
    }

    fun createVirtualDisplay(name: String, width: Int, height: Int, dpi: Int, surface: Surface): VirtualDisplay? {
        val p = projection ?: return null
        return p.createVirtualDisplay(
            name, width, height, dpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, surface, null, null
        )
    }

    /** One-shot screenshot (protocol §4) using the held session, or null. */
    fun takeScreenshot(width: Int, height: Int, dpi: Int): Screenshot? {
        val p = projection ?: return null
        val reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2)
        var display: VirtualDisplay? = null
        return try {
            display = p.createVirtualDisplay(
                "motomirror-screenshot", width, height, dpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, reader.surface, null, null
            )
            // Give the compositor one frame (~1 s per protocol §4).
            Thread.sleep(1000)
            val image = reader.acquireLatestImage() ?: return null
            try {
                val planes = image.planes
                val buffer = planes[0].buffer
                val pixelStride = planes[0].pixelStride
                val rowStride = planes[0].rowStride
                val rowPadding = rowStride - pixelStride * width
                val bitmap = Bitmap.createBitmap(width + rowPadding / pixelStride, height, Bitmap.Config.ARGB_8888)
                bitmap.copyPixelsFromBuffer(buffer)
                val cropped = Bitmap.createBitmap(bitmap, 0, 0, width, height)
                val out = ByteArrayOutputStream()
                cropped.compress(Bitmap.CompressFormat.PNG, 100, out)
                if (cropped != bitmap) cropped.recycle()
                bitmap.recycle()
                Screenshot(width, height, out.toByteArray())
            } finally { image.close() }
        } catch (_: Exception) { null }
        finally {
            try { display?.release() } catch (_: Exception) {}
            try { reader.close() } catch (_: Exception) {}
        }
    }

    data class Screenshot(val width: Int, val height: Int, val png: ByteArray)

    fun screenSize(): Triple<Int, Int, Int> {
        val wm = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val m = DisplayMetrics()
        @Suppress("DEPRECATION")
        wm.defaultDisplay.getRealMetrics(m)
        return Triple(m.widthPixels, m.heightPixels, m.densityDpi)
    }

    fun release() {
        try { projection?.stop() } catch (_: Exception) {}
        projection = null
    }
}
