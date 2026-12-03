package com.srihari.motomirror

import android.app.Activity
import android.app.AppOpsManager
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast

/**
 * Plain Android Views (NOT Jetpack Compose — keep the build light):
 * status, the current 6-digit pairing code (rotates every 5 min), and a
 * permissions checklist (screen-capture consent, accessibility service,
 * battery-optimisation exemption, PACKAGE_USAGE_STATS grant).
 */
class MainActivity : Activity() {

    companion object {
        @Volatile private var topActivity: Activity? = null
        fun topActivityOrNull(): Activity? = topActivity

        private const val REQUEST_CAPTURE = 1001

        @Volatile private var pairingCode: String = PairingCode.generate()
        @Volatile private var pairingIssuedAt: Long = System.currentTimeMillis()
        @Volatile private var pairingActive: Boolean = true

        /** Current code + issue time, or null when pairing is not active. */
        fun currentPairingCode(): Pair<String, Long>? =
            if (pairingActive) pairingCode to pairingIssuedAt else null

        fun onPaired() {
            // Rotate the code after a successful pairing so it cannot be reused.
            pairingCode = PairingCode.generate()
            pairingIssuedAt = System.currentTimeMillis()
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private lateinit var statusView: TextView
    private lateinit var codeView: TextView
    private lateinit var checklistView: TextView
    private lateinit var tokenView: TextView

    private val rotateRunnable = object : Runnable {
        override fun run() {
            if (PairingCode.isExpired(pairingIssuedAt, System.currentTimeMillis())) {
                pairingCode = PairingCode.generate()
                pairingIssuedAt = System.currentTimeMillis()
            }
            updateViews()
            handler.postDelayed(this, 10_000)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Crash capture first: if the last launch died, show its trace
        // instead of starting the service again — the trace is the evidence
        // (screenshot it and send it to the Mac). The service is NOT
        // started on this launch until the report is cleared.
        CrashReporter.install(this)
        val lastCrash = CrashReporter.readLastCrash(this)
        if (lastCrash != null) {
            showCrashScreen(lastCrash)
            return
        }
        topActivity = this
        MirrorService.start(this)
        // FCM wake (protocol §2.7): fetch + store the registration token so
        // hello/pair can report it to the Mac. Guarded no-op when Firebase
        // is unconfigured, and failure-tolerant — never blocks startup.
        try { FcmManager.fetchAndStoreToken(this, PairingStore(this)) } catch (_: Throwable) { }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48, 48, 48, 48)
        }
        statusView = TextView(this).apply { textSize = 18f }
        codeView = TextView(this).apply { textSize = 42f }
        tokenView = TextView(this).apply { textSize = 14f }
        checklistView = TextView(this).apply { textSize = 15f }
        val grantCapture = Button(this).apply {
            text = "Grant screen capture (one tap per boot)"
            setOnClickListener { requestCapture() }
        }
        val enableAccessibility = Button(this).apply {
            text = "Enable MotoMirror accessibility service"
            setOnClickListener {
                startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
            }
        }
        val batteryButton = Button(this).apply {
            text = "Exempt from battery optimisation"
            setOnClickListener {
                try {
                    val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                        data = Uri.parse("package:$packageName")
                    }
                    startActivity(intent)
                } catch (_: Throwable) {
                    startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                }
            }
        }
        val usageButton = Button(this).apply {
            text = "Allow usage access (foreground app)"
            setOnClickListener { startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)) }
        }
        val smartLockButton = Button(this).apply {
            text = "Smart Lock / Extend Unlock guide"
            setOnClickListener {
                Toast.makeText(this@MainActivity,
                    "Settings → Security → Extend Unlock: add this Mac as a trusted Bluetooth device, or your home as a trusted place. Then the phone stays unlocked near the Mac. See docs/SETUP-COMPANION.md.",
                    Toast.LENGTH_LONG).show()
            }
        }
        val rotateButton = Button(this).apply {
            text = "Rotate pairing code now"
            setOnClickListener {
                pairingCode = PairingCode.generate()
                pairingIssuedAt = System.currentTimeMillis()
                updateViews()
            }
        }
        root.addView(statusView)
        root.addView(codeView)
        root.addView(tokenView)
        root.addView(checklistView)
        root.addView(grantCapture)
        root.addView(enableAccessibility)
        root.addView(batteryButton)
        root.addView(usageButton)
        root.addView(smartLockButton)
        root.addView(rotateButton)
        setContentView(root)
        handler.post(rotateRunnable)
    }

    /**
     * Shown instead of the normal screen when the previous launch crashed.
     * The full trace is on screen so it can be screenshotted and sent to
     * the Mac; the service is not started until the report is cleared.
     */
    private fun showCrashScreen(trace: String) {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(32, 32, 32, 32)
        }
        val title = TextView(this).apply {
            text = "MotoMirror crashed last time — here is why:"
            textSize = 18f
        }
        val traceView = TextView(this).apply {
            text = trace
            textSize = 11f
            setTextIsSelectable(true)
        }
        val scroll = android.widget.ScrollView(this).apply {
            addView(traceView)
        }
        val clearButton = Button(this).apply {
            text = "Clear this report and start MotoMirror"
            setOnClickListener {
                CrashReporter.clearLastCrash(this@MainActivity)
                recreate()
            }
        }
        val shareButton = Button(this).apply {
            text = "Share this report"
            setOnClickListener {
                val intent = Intent(Intent.ACTION_SEND).apply {
                    type = "text/plain"
                    putExtra(Intent.EXTRA_TEXT, trace)
                }
                startActivity(Intent.createChooser(intent, "Share crash report"))
            }
        }
        root.addView(title)
        root.addView(scroll, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f))
        root.addView(clearButton)
        root.addView(shareButton)
        setContentView(root)
    }

    override fun onResume() {
        super.onResume()
        topActivity = this
        updateViews()
    }

    override fun onDestroy() {
        handler.removeCallbacks(rotateRunnable)
        if (topActivity === this) topActivity = null
        super.onDestroy()
    }

    private fun updateViews() {
        val store = try { PairingStore(this) } catch (_: Throwable) { null }
        statusView.text = "MotoMirror companion — listening on port ${Protocol.PORT}\n" +
            "Device id: ${store?.deviceId() ?: "?"}\n" +
            "NSD: _motomirror._tcp (ver=1)"
        codeView.text = "Pairing code: $pairingCode"
        tokenView.text = if (store?.isPaired() == true) "Paired with a Mac ✓ (token stored${if (store.usedEncrypted) " encrypted" else " — PLAIN, see README"})"
            else "Not paired yet — enter the code above on the Mac."
        val pm = getSystemService(POWER_SERVICE) as PowerManager
        val fcmStatus = try {
            when {
                store?.getFcmToken() != null -> "✓ token stored (Mac can wake via FCM)"
                FcmManager.isConfigured(this) -> "… configured, waiting for token"
                else -> "not configured — direct connect only (see README)"
            }
        } catch (_: Throwable) { "unknown" }
        val checks = listOf(
            "Screen capture: " + checkMark(captureGranted()),
            "Accessibility service: " + checkMark(InputService.isEnabled(this)),
            "Battery optimisation exemption: " + checkMark(pm.isIgnoringBatteryOptimizations(packageName)),
            "Usage access (PACKAGE_USAGE_STATS): " + checkMark(usageAccessGranted()),
            "FCM wake: $fcmStatus"
        )
        checklistView.text = "Setup checklist:\n" + checks.joinToString("\n") { "  $it" }
    }

    private fun checkMark(ok: Boolean) = if (ok) "✓ done" else "✗ needed"

    private fun captureGranted(): Boolean {
        // The service holds the MediaProjection once granted; there is no
        // direct query, so we track it via a prefs flag set on grant.
        return getSharedPreferences("motomirror_device", MODE_PRIVATE)
            .getBoolean("capture_granted", false)
    }

    private fun usageAccessGranted(): Boolean {
        val appOps = getSystemService(APP_OPS_SERVICE) as AppOpsManager
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            appOps.unsafeCheckOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, android.os.Process.myUid(), packageName)
        } else {
            @Suppress("DEPRECATION")
            appOps.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, android.os.Process.myUid(), packageName)
        }
        return mode == AppOpsManager.MODE_ALLOWED
    }

    private fun requestCapture() {
        val mgr = getSystemService(MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        startActivityForResult(mgr.createScreenCaptureIntent(), REQUEST_CAPTURE)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_CAPTURE) {
            if (resultCode == RESULT_OK && data != null) {
                // Hand the grant to the service, which holds it for its lifetime.
                val intent = Intent(this, MirrorService::class.java).apply {
                    putExtra(MirrorService.EXTRA_CAPTURE_RESULT_CODE, resultCode)
                    putExtra(MirrorService.EXTRA_CAPTURE_DATA, data)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent)
                else startService(intent)
                getSharedPreferences("motomirror_device", MODE_PRIVATE).edit()
                    .putBoolean("capture_granted", true).apply()
                Toast.makeText(this, "Screen capture granted — covers all mirror sessions until reboot.", Toast.LENGTH_LONG).show()
            } else {
                Toast.makeText(this, "Screen capture was not granted.", Toast.LENGTH_LONG).show()
            }
            updateViews()
        }
    }

}
