package com.srihari.motomirror

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/**
 * BOOT_COMPLETED restarts MirrorService (PLAN §2.1) — but only when FCM
 * is NOT configured.
 *
 * "Truly off" behaviour (protocol §2.7/§2.8, phase 4): when FCM is
 * configured, the phone stays off at boot — no listening service, no
 * relay dial-out — until an FCM wake arrives
 * ([MotoMirrorMessagingService] starts the service on a wake message) or
 * the user opens the app ([MainActivity] starts it). That is the whole
 * point of push wake: the phone uses no power until the Mac calls it.
 * When FCM is NOT configured there is no wake path at all, so boot start
 * stays as in v1: the direct-connect listener needs the service running
 * for the Mac to reach the phone.
 *
 * Either way, once the service starts it dials the relay if one is
 * configured and the phone is paired ([MirrorService]), so the FCM-wake
 * start and the boot start both end up relay-connected.
 */
class WakeReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "WakeReceiver"
    }

    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action == Intent.ACTION_BOOT_COMPLETED) {
            // A reboot ends the held MediaProjection: the one-tap grant must
            // be given again, so clear the checklist flag with it.
            context.getSharedPreferences("motomirror_device", Context.MODE_PRIVATE)
                .edit().putBoolean("capture_granted", false).apply()
            if (FcmManager.isConfigured(context)) {
                // FCM wake is available: stay off until a wake or the user
                // opens the app. No service, no listener, no relay dial.
                Log.i(TAG, "boot: FCM configured, staying off until a wake or app launch")
            } else {
                MirrorService.start(context)
            }
        }
    }
}
