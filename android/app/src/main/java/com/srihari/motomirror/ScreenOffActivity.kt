package com.srihari.motomirror

import android.app.Activity
import android.os.Bundle
import android.provider.Settings
import android.view.WindowManager
import android.widget.FrameLayout
import android.graphics.Color

/**
 * Black overlay for screenOff=true (protocol §2.2 / PLAN §2.2).
 * True panel-off needs DEVICE_POWER, unavailable to a normal app, so v1
 * dims the physical display to minimum brightness and shows a full-screen
 * black overlay while the virtual display keeps rendering. The overlay is
 * dismissed when mirroring stops (or the user taps it — it is not a lock).
 */
class ScreenOffActivity : Activity() {
    companion object {
        @Volatile private var instance: ScreenOffActivity? = null
        fun finishIfRunning() { instance?.finish() }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        instance = this
        // Minimum brightness while the overlay is up.
        try {
            val lp = window.attributes
            lp.screenBrightness = 0.01f
            window.attributes = lp
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } catch (_: Exception) {}
        val view = FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }
        view.setOnClickListener { finish() }
        setContentView(view)
        // Also drop the system brightness setting to minimum while active.
        try {
            if (Settings.System.canWrite(this)) {
                Settings.System.putInt(contentResolver, Settings.System.SCREEN_BRIGHTNESS, 1)
            }
        } catch (_: Exception) {}
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }
}
