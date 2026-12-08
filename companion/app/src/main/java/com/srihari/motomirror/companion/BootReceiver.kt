package com.srihari.motomirror.companion

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val settings = SettingsStore(context)
        if (!settings.autoStart || !settings.wantsConnection) return
        val service = Intent(context, CompanionService::class.java)
        // With a push token registered, boot only needs a short-lived
        // connection; later wakes come from FCM. Without one, keep the
        // persistent connection so the phone stays reachable at all.
        if (settings.pushToken.isNotEmpty()) {
            service.putExtra(CompanionService.EXTRA_IDLE_MINUTES, 5)
        }
        if (Build.VERSION.SDK_INT >= 26) {
            context.startForegroundService(service)
        } else {
            context.startService(service)
        }
    }
}
