package com.srihari.motomirror.companion

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper

/**
 * Foreground service owning the relay connection.
 *
 * Every start is short-lived by default: the service connects, does its
 * work, and stops itself after [EXTRA_IDLE_MINUTES] without a command
 * (or 90 s if it never connects). Standby is therefore genuinely zero —
 * no socket, no timer, no wakelock. A wake push, boot, or opening the
 * app revives it. (EXTRA_IDLE_MINUTES=0 opts back into persistence.)
 */
class CompanionService : Service() {
    private var relay: RelayClient? = null
    private var idleMinutes: Int = 0
    private var startedAtMs: Long = 0
    private var everConnected = false
    private val ticker = Handler(Looper.getMainLooper())
    private val tick = object : Runnable {
        override fun run() {
            if (idleMinutes > 0) {
                val now = System.currentTimeMillis()
                val connected = relay?.connectedAtMs ?: 0
                if (connected > 0) everConnected = true
                val lastCommand = CommandDispatcher.lastCommandAtMs
                val idleFor = now - maxOf(lastCommand, connected, startedAtMs)
                if (everConnected && idleFor > idleMinutes * 60_000L) {
                    stopSelf()
                    return
                }
                if (!everConnected && now - startedAtMs > 90_000) {
                    stopSelf()
                    return
                }
            }
            ticker.postDelayed(this, 15_000)
        }
    }

    override fun onCreate() {
        super.onCreate()
        running = true
        startedAtMs = System.currentTimeMillis()
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.channel_name),
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = getString(R.string.channel_description)
        }
        (getSystemService(NOTIFICATION_SERVICE) as NotificationManager)
            .createNotificationChannel(channel)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Zero-idle by default: every start is short-lived unless a caller
        // explicitly passes EXTRA_IDLE_MINUTES=0. The service stops itself
        // after the idle window; FCM/boot/app relaunch revives it. While
        // stopped there is no socket, no timer, no wakelock — nothing.
        idleMinutes = intent?.getIntExtra(EXTRA_IDLE_MINUTES, DEFAULT_IDLE_MINUTES)
            ?: DEFAULT_IDLE_MINUTES
        startInForeground()
        if (relay == null) {
            val settings = SettingsStore(this)
            relay = RelayClient(this, settings, CommandDispatcher(this)).also { it.start() }
            ticker.postDelayed(tick, 15_000)
        }
        return START_NOT_STICKY
    }

    private fun startInForeground() {
        val openApp = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val notification: Notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(RelayClient.latestStatus.summary)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setContentIntent(openApp)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    override fun onDestroy() {
        running = false
        ticker.removeCallbacks(tick)
        relay?.stop()
        relay = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        const val CHANNEL_ID = "companion"
        const val NOTIFICATION_ID = 1
        const val EXTRA_IDLE_MINUTES = "idleMinutes"
        const val DEFAULT_IDLE_MINUTES = 5

        @Volatile
        var running = false
            private set
    }
}
