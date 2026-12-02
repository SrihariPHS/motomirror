package com.srihari.motomirror

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.hardware.display.VirtualDisplay
import android.media.projection.MediaProjection
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Foreground-service type for the current state (protocol §2.1).
 *
 * Idle → DATA_SYNC. The service must NOT be a mediaProjection foreground
 * service while idle: Android 14 throws a SecurityException when a
 * mediaProjection foreground service is started before the user has granted
 * screen capture (no MediaProjection exists yet), which crashed the app on
 * launch. It only becomes a mediaProjection service while a mirror is
 * actually running, and drops back to dataSync when the mirror stops.
 *
 * Pure function of the mirroring flag (no Android framework calls) so it
 * is unit-testable with plain JUnit.
 */
internal fun mirrorForegroundServiceType(mirroring: Boolean): Int =
    if (mirroring) ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
    else ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC

/**
 * Foreground service (PLAN §2.1). Started on BOOT_COMPLETED and app launch.
 *
 * Idle state: holds the listening socket on port 17431 + NSD registration
 * and does nothing else — no capture, no encoder, no polling.
 * On start_mirror: MediaProjection → VirtualDisplay → MediaCodec AVC →
 * binary 0x01 frames to the Mac. On stop / idle timeout: encoder and
 * virtual display stop, socket stays open.
 */
class MirrorService : Service() {
    companion object {
        private const val TAG = "MirrorService"
        const val CHANNEL_ID = "motomirror_service"
        const val NOTIFICATION_ID = 1
        const val ACTION_START = "com.srihari.motomirror.START"
        const val EXTRA_CAPTURE_RESULT_CODE = "capture_result_code"
        const val EXTRA_CAPTURE_DATA = "capture_data"

        @Volatile private var instance: MirrorService? = null

        fun onAccessibilityEvent(event: AccessibilityEvent?) {
            val svc = instance ?: return
            if (event?.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
                event.packageName?.toString()?.let { pkg ->
                    svc.server?.broadcastEvent(Protocol.event("app_changed", mapOf("package" to Json.str(pkg))))
                }
            }
        }

        fun start(context: Context) {
            val intent = Intent(context, MirrorService::class.java).apply { action = ACTION_START }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(intent)
            else context.startService(intent)
        }
    }

    lateinit var store: PairingStore
        private set
    lateinit var capture: ScreenCapture
        private set
    private lateinit var discovery: Discovery
    var server: CompanionServer? = null
        private set

    private val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    private var encoderJob: Job? = null
    private var watchdogJob: Job? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var screenOffIntent: Intent? = null
    private var relayClient: RelayClient? = null

    @Volatile private var mirroring = false
    val isMirroring: Boolean get() = mirroring

    private var encoder: VideoEncoder? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var currentQuality: Protocol.Quality? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        store = PairingStore(this)
        capture = ScreenCapture(this)
        discovery = Discovery(this, store.deviceId())
        server = CompanionServer(this, store, this)
        server?.pairingUi = object : CompanionServer.PairingUi {
            override fun currentCode(): Pair<String, Long>? = MainActivity.currentPairingCode()
            override fun onPaired() { MainActivity.onPaired() }
        }
        createNotificationChannel()
        startForegroundWithType()
        server?.start(Protocol.PORT)
        discovery.start(Protocol.PORT)
        startRelayIfConfigured()
        startWatchdog()
        Log.i(TAG, "service started, listening on ${Protocol.PORT}")
    }

    /**
     * Relay transport (protocol §2.8): when a relay URL is configured AND
     * the phone is paired, dial the relay and hold the connection. Called
     * on every service start — boot/app-launch and the FCM-wake start
     * alike — and again when a pairing token is issued (see [onPaired]).
     * Idempotent: a running client is left alone. When no relay URL is
     * configured, or the phone is not paired yet, nothing dials out.
     */
    fun startRelayIfConfigured() {
        if (relayClient != null) return
        val srv = server ?: return
        val endpoint = RelayConfig.parse(BuildConfig.RELAY_URL) ?: return
        val token = store.getToken()
        if (token == null) {
            Log.i(TAG, "relay configured but phone is not paired; relay disabled until pairing")
            return
        }
        relayClient = RelayClient(srv, { store.getToken() }, endpoint).also { it.start() }
        Log.i(TAG, "relay client started for ${endpoint.host}")
    }

    /**
     * Called by [CompanionServer] when `pair` issues a fresh token: the
     * service may have started unpaired (relay held off), and the relay
     * can dial now without waiting for a service restart.
     */
    fun onPaired() {
        startRelayIfConfigured()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(CHANNEL_ID, "MotoMirror companion",
                NotificationManager.IMPORTANCE_LOW).apply {
                description = "MotoMirror listens for your Mac. No screen capture runs while idle."
            }
            (getSystemService(NOTIFICATION_SERVICE) as NotificationManager).createNotificationChannel(channel)
        }
    }

    /**
     * (Re)assert the foreground state with the given type ([ServiceInfo]
     * FOREGROUND_SERVICE_TYPE_* constant). Safe to call when the type does
     * not change; startForeground with the same id just updates the
     * notification.
     */
    private fun setForegroundType(type: Int) {
        val intent = Intent(this, MainActivity::class.java)
        val pending = PendingIntent.getActivity(this, 0, intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("MotoMirror")
            .setContentText("Listening for your Mac — idle, no screen capture running.")
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentIntent(pending)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, type)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun startForegroundWithType() {
        setForegroundType(mirrorForegroundServiceType(mirroring))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_START) {
            // Re-assert foreground + listener after a restart.
            server?.start(Protocol.PORT)
            discovery.start(Protocol.PORT)
            startRelayIfConfigured()
        }
        if (intent?.hasExtra(EXTRA_CAPTURE_DATA) == true) {
            val code = intent.getIntExtra(EXTRA_CAPTURE_RESULT_CODE, 0)
            val data = intent.getParcelableExtra<Intent>(EXTRA_CAPTURE_DATA)
            capture.onActivityResult(code, data)
        }
        return START_STICKY
    }

    fun hasCaptureConsent(): Boolean = capture.hasConsent

    /** Called from MainActivity after the user taps "Start now". */
    fun setCaptureResult(resultCode: Int, data: Intent?) = capture.onActivityResult(resultCode, data)

    /**
     * Best-effort unlock (PLAN §2.5): wake-lock, turn screen on,
     * requestDismissKeyguard(). Cannot dismiss a PIN/pattern/password lock
     * — reports locked state instead; see docs/SETUP-COMPANION.md
     * (Smart Lock / Extend Unlock).
     */
    fun wakeAndDismissKeyguard() {
        try {
            val pm = getSystemService(POWER_SERVICE) as PowerManager
            val wl = pm.newWakeLock(
                PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                "motomirror:wake")
            wl.acquire(10_000)
            wakeLock = wl
            val km = getSystemService(KEYGUARD_SERVICE) as KeyguardManager
            MainActivity.topActivityOrNull()?.let { activity ->
                km.requestDismissKeyguard(activity, null)
            }
        } catch (e: Exception) {
            Log.w(TAG, "wake/dismiss failed", e)
        }
    }

    /** start_mirror: build encoder + virtual display, stream frames. Returns encoded size or null. */
    fun startMirror(quality: Protocol.Quality): VideoEncoder.Size? {
        if (!capture.hasConsent) return null
        stopMirrorInternal()
        val (sw, sh, dpi) = capture.screenSize()
        val enc = VideoEncoder()
        val size = try { enc.start(sw, sh, quality) } catch (e: Exception) {
            Log.e(TAG, "encoder start failed", e)
            return null
        }
        val surface = enc.inputSurface ?: run { enc.stop(); return null }
        val vd = capture.createVirtualDisplay("motomirror-mirror", size.width, size.height, dpi, surface)
            ?: run { enc.stop(); return null }
        encoder = enc
        virtualDisplay = vd
        currentQuality = quality
        mirroring = true
        // A MediaProjection exists now, so the service may (and must) be a
        // mediaProjection foreground service while the mirror runs.
        setForegroundType(mirrorForegroundServiceType(true))
        if (quality.stayAwake) acquireStayAwakeLock()
        if (quality.screenOff) applyScreenOff(true)
        encoderJob = scope.launch {
            while (mirroring) {
                enc.drain { pts, keyframe, nal ->
                    sendBinary(BinaryFrame.video(pts, keyframe, nal))
                }
                delay(16)
            }
        }
        Log.i(TAG, "mirroring ${size.width}x${size.height} @ ${quality.bitrateMbps} Mbps ${quality.maxFps} fps")
        return size
    }

    fun requestKeyframe() { encoder?.requestKeyframe() }

    fun stopMirror() {
        stopMirrorInternal()
        // The MediaProjection is gone, so the mediaProjection type must not
        // be held any longer — back to the idle type.
        setForegroundType(mirrorForegroundServiceType(false))
        applyScreenOff(false)
        releaseStayAwakeLock()
    }

    private fun stopMirrorInternal() {
        mirroring = false
        encoderJob?.cancel(); encoderJob = null
        try { virtualDisplay?.release() } catch (_: Exception) {}
        virtualDisplay = null
        encoder?.stop(); encoder = null
        currentQuality = null
    }

    fun onClientDisconnected() {
        // Keep the mirror running only while a client is attached is not
        // required by the protocol; stop on disconnect to save battery.
        if (mirroring) stopMirror()
    }

    fun takeScreenshot(): ScreenCapture.Screenshot? {
        val (sw, sh, dpi) = capture.screenSize()
        return capture.takeScreenshot(sw, sh, dpi)
    }

    fun sendBinary(payload: ByteArray) { server?.broadcastBinary(payload) }

    private fun acquireStayAwakeLock() {
        try {
            val pm = getSystemService(POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "motomirror:stay-awake").apply {
                acquire(10 * 60 * 1000L)
            }
        } catch (_: Exception) {}
    }

    private fun releaseStayAwakeLock() {
        try { if (wakeLock?.isHeld == true) wakeLock?.release() } catch (_: Exception) {}
        wakeLock = null
    }

    /**
     * screenOff (protocol §2.2): true panel-off needs DEVICE_POWER, which a
     * normal app cannot hold. V1: minimum brightness + black overlay
     * activity (ScreenOffActivity). Documented limitation.
     */
    private fun applyScreenOff(on: Boolean) {
        try {
            if (on) {
                val intent = Intent(this, ScreenOffActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                screenOffIntent = intent
                startActivity(intent)
            } else {
                ScreenOffActivity.finishIfRunning()
            }
        } catch (e: Exception) {
            Log.w(TAG, "screenOff overlay failed", e)
        }
    }

    /** Idle-timeout watchdog (protocol §3.5): 120 s silence → stop encoder; +120 s → close is handled by the server socket timeout path. */
    private fun startWatchdog() {
        watchdogJob = scope.launch {
            while (true) {
                delay(30_000)
                val idleFor = System.currentTimeMillis() - (server?.lastMessageAt ?: System.currentTimeMillis())
                if (mirroring && idleFor > CompanionServer.IDLE_STOP_MS) {
                    Log.i(TAG, "idle timeout: stopping encoder")
                    stopMirror()
                }
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        stopMirrorInternal()
        watchdogJob?.cancel()
        relayClient?.stop()
        relayClient = null
        discovery.stop()
        server?.stop()
        capture.release()
        scope.cancel()
        instance = null
        super.onDestroy()
    }
}
