package com.srihari.motomirror

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * BOOT_COMPLETED restarts MirrorService (PLAN §2.1).
 * FCM is phase 4 — NOT implemented here; there is no Firebase dependency
 * and no google-services.json (see android/README.md). The primary wake
 * path in v1 is the direct connect: the Mac opens a TCP/WebSocket
 * connection to the stored endpoint and the listening service accepts it.
 */
class WakeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action == Intent.ACTION_BOOT_COMPLETED) {
            // A reboot ends the held MediaProjection: the one-tap grant must
            // be given again, so clear the checklist flag with it.
            context.getSharedPreferences("motomirror_device", Context.MODE_PRIVATE)
                .edit().putBoolean("capture_granted", false).apply()
            MirrorService.start(context)
        }
    }
}
