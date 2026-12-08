package com.srihari.motomirror.companion

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import com.google.android.material.button.MaterialButton
import com.google.android.material.card.MaterialCardView
import com.google.android.material.switchmaterial.SwitchMaterial
import com.google.android.material.textfield.TextInputEditText
import com.google.android.material.textfield.TextInputLayout

/**
 * Pairing and control panel. Status first: what the relay connection is doing,
 * whether Tailscale is up, and the permissions the agent needs.
 */
class MainActivity : Activity() {
    private lateinit var settings: SettingsStore
    private lateinit var hostField: TextInputEditText
    private lateinit var portField: TextInputEditText
    private lateinit var tokenField: TextInputEditText
    private lateinit var codeField: TextInputEditText
    private lateinit var autoStartSwitch: SwitchMaterial
    private lateinit var allowUnlockSwitch: SwitchMaterial
    private lateinit var statusDot: View
    private lateinit var statusTitle: TextView
    private lateinit var targetLine: TextView
    private lateinit var transportLine: TextView
    private lateinit var tailscaleButton: MaterialButton
    private lateinit var checklistText: TextView
    private lateinit var grantLogText: TextView
    private lateinit var tailscalePill: TextView
    private lateinit var batteryPill: TextView
    private lateinit var accessibilityPill: TextView
    private lateinit var notificationsPill: TextView
    private lateinit var connectButton: MaterialButton
    private lateinit var pairButton: MaterialButton
    private val handler = Handler(Looper.getMainLooper())

    private val refresh = object : Runnable {
        override fun run() {
            render()
            handler.postDelayed(this, 1_000)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        settings = SettingsStore(this)
        setContentView(buildUI())
        hostField.setText(settings.relayHost)
        portField.setText(settings.relayPort.toString())
        tokenField.setText(settings.token)
        autoStartSwitch.isChecked = settings.autoStart
        allowUnlockSwitch.isChecked = settings.allowUnlock
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }
        if (settings.isConfigured() && settings.wantsConnection) startRelay()
    }

    override fun onResume() {
        super.onResume()
        handler.post(refresh)
    }

    override fun onPause() {
        super.onPause()
        handler.removeCallbacks(refresh)
    }

    // MARK: - UI

    private fun buildUI(): View {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(20), dp(20), dp(28))
        }
        column.addView(TextView(this).apply {
            text = "PocketDeck"
            textSize = 26f
        })
        column.addView(TextView(this).apply {
            text = "Your agent reaches this phone through a relay on your Mac - no cable and no wireless debugging."
            textSize = 14f
            setPadding(0, dp(6), 0, dp(16))
        })

        column.addView(statusCard())
        column.addView(pairCard())
        column.addView(connectionCard())
        column.addView(permissionsCard())
        column.addView(grantCard())
        column.addView(TextView(this).apply {
            text = "The phone dials out to the relay, so it works on any network. Keep Tailscale on for access from anywhere."
            textSize = 12f
            setPadding(0, dp(16), 0, 0)
        })

        return ScrollView(this).apply { addView(column) }
    }

    private fun card(title: String? = null): Pair<MaterialCardView, LinearLayout> {
        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(16), dp(16), dp(16))
        }
        val card = MaterialCardView(this).apply {
            radius = dp(16).toFloat()
            cardElevation = dp(1).toFloat()
            strokeWidth = 0
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = dp(12) }
            addView(content)
        }
        if (title != null) {
            content.addView(TextView(this).apply {
                text = title
                textSize = 17f
                setPadding(0, 0, 0, dp(10))
            })
        }
        return card to content
    }

    private fun statusCard(): View {
        val (card, content) = card()
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        statusDot = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(dp(12), dp(12)).apply { marginEnd = dp(10) }
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(0xFFEF4444.toInt())
            }
        }
        statusTitle = TextView(this).apply {
            text = "Connecting…"
            textSize = 18f
        }
        row.addView(statusDot)
        row.addView(statusTitle)
        content.addView(row)
        targetLine = TextView(this).apply {
            text = "Target -"
            textSize = 13f
            setPadding(0, dp(4), 0, dp(2))
        }
        content.addView(targetLine)
        transportLine = TextView(this).apply {
            text = "Transport -"
            textSize = 13f
            setPadding(0, 0, 0, dp(10))
        }
        content.addView(transportLine)

        val pills = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        tailscalePill = pill("Tailscale off") { openTailscale() }
        batteryPill = pill("Battery -") {
            startActivity(
                Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:$packageName")
                )
            )
        }
        pills.addView(tailscalePill)
        pills.addView(batteryPill)
        content.addView(pills)
        val pills2 = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, dp(6), 0, 0)
        }
        accessibilityPill = pill("Accessibility off") {
            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        }
        notificationsPill = pill("Notifications off") {
            startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        }
        pills2.addView(accessibilityPill)
        pills2.addView(notificationsPill)
        content.addView(pills2)

        tailscaleButton = MaterialButton(this).apply {
            text = "Open Tailscale"
            setPadding(0, dp(8), 0, 0)
            setOnClickListener { openTailscale() }
        }
        content.addView(tailscaleButton)

        connectButton = MaterialButton(this).apply {
            text = "Connect"
            setOnClickListener {
                if (CompanionService.running) {
                    settings.wantsConnection = false
                    stopService(Intent(this@MainActivity, CompanionService::class.java))
                } else {
                    save()
                    startRelay()
                }
            }
        }
        content.addView(connectButton)
        return card
    }

    private fun pairCard(): View {
        val (card, content) = card("Pair automatically")
        content.addView(TextView(this).apply {
            text = "On the Mac run `motomirrorctl companion serve`. It prints a 6-digit pairing code. Enter it here and the app finds the relay by itself."
            textSize = 13f
            setPadding(0, 0, 0, dp(8))
        })
        val layout = TextInputLayout(this).apply {
            hint = "Pairing code"
            boxBackgroundMode = TextInputLayout.BOX_BACKGROUND_OUTLINE
        }
        codeField = TextInputEditText(this).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            textSize = 15f
        }
        layout.addView(codeField)
        content.addView(layout)
        pairButton = MaterialButton(this).apply {
            text = "Pair with code"
            setOnClickListener { pair() }
        }
        content.addView(pairButton)
        return card
    }

    private fun connectionCard(): View {
        val (card, content) = card("Relay")
        hostField = textField(
            content, "Relay host",
            "192.168.1.20, 100.x.y.z (one or more, comma separated)",
            InputType.TYPE_CLASS_TEXT
        )
        portField = textField(content, "Relay port", "8765", InputType.TYPE_CLASS_NUMBER)
        tokenField = textField(content, "Pairing token", "token", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD)
        autoStartSwitch = SwitchMaterial(this).apply { text = "Reconnect after reboot" }
        content.addView(autoStartSwitch)
        allowUnlockSwitch = SwitchMaterial(this).apply {
            text = "Allow agents to request unlock"
            isChecked = true
        }
        content.addView(allowUnlockSwitch)
        content.addView(MaterialButton(this).apply {
            text = "Save and connect"
            setOnClickListener {
                save()
                startRelay()
                toast("Saved")
            }
        })
        return card
    }

    private fun permissionsCard(): View {
        val (card, content) = card("Permissions the agent needs")
        checklistText = TextView(this).apply {
            textSize = 13f
            setPadding(0, 0, 0, dp(10))
        }
        content.addView(checklistText)
        content.addView(permissionButton("Accessibility service", {
            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        }))
        content.addView(permissionButton("Notification access", {
            startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        }))
        content.addView(permissionButton("Ignore battery optimization", {
            try {
                startActivity(
                    Intent(
                        Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:$packageName")
                    )
                )
            } catch (_: Exception) {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            }
        }))
        return card
    }

    private fun grantCard(): View {
        val (card, content) = card("Unlock consent log")
        content.addView(TextView(this).apply {
            text = "Every unlock request, grant, denial and expiry. A grant only skips the Allow tap — the system lock prompt still happens every time."
            textSize = 13f
            setPadding(0, 0, 0, dp(8))
        })
        grantLogText = TextView(this).apply {
            textSize = 12f
            text = "No unlock requests yet."
        }
        content.addView(grantLogText)
        content.addView(MaterialButton(this).apply {
            text = "Revoke unlock grant"
            setPadding(0, dp(8), 0, 0)
            setOnClickListener {
                val store = ConsentStore(this@MainActivity)
                store.grantUntilMs = 0
                store.grantMinutes = 0
                store.record("revoked", "grant revoked by user in app")
                toast("Unlock grant revoked")
            }
        })
        return card
    }

    private fun textField(
        parent: LinearLayout,
        hint: String,
        placeholder: String,
        type: Int
    ): TextInputEditText {
        val layout = TextInputLayout(this).apply {
            this.hint = hint
            boxBackgroundMode = TextInputLayout.BOX_BACKGROUND_OUTLINE
            setPadding(0, dp(6), 0, 0)
        }
        val field = TextInputEditText(this).apply {
            inputType = type
            this.hint = placeholder
            textSize = 15f
        }
        layout.addView(field)
        parent.addView(layout)
        return field
    }

    private fun permissionButton(label: String, action: () -> Unit): MaterialButton =
        MaterialButton(this, null, com.google.android.material.R.attr.materialButtonOutlinedStyle).apply {
            text = label
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
            setOnClickListener { action() }
        }

    private fun pill(label: String, action: () -> Unit): TextView =
        TextView(this).apply {
            text = label
            textSize = 12f
            setPadding(dp(10), dp(5), dp(10), dp(5))
            background = GradientDrawable().apply {
                cornerRadius = dp(30).toFloat()
                setColor(0xFFEEF2F6.toInt())
            }
            setOnClickListener { action() }
            setTextColor(0xFF1F2937.toInt())
        }.also {
            it.layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { marginEnd = dp(8) }
        }

    // MARK: - State

    private fun render() {
        val status = RelayClient.latestStatus
        statusTitle.text = status.summary
        statusDot.background = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(
                when (status.state) {
                    RelayClient.State.CONNECTED -> 0xFF22C55E.toInt()
                    RelayClient.State.CONNECTING, RelayClient.State.RETRYING -> 0xFFF59E0B.toInt()
                    else -> 0xFFEF4444.toInt()
                }
            )
        }
        val host = hostField.text?.toString()?.ifEmpty { settings.relayHost }.orEmpty()
        val port = portField.text?.toString()?.ifEmpty { settings.relayPort.toString() }.orEmpty()
        targetLine.text = "Target $host:$port"

        val latency = when {
            status.rttMs > 0 -> " · ${status.rttMs} ms"
            status.connectMs > 0 -> " · connected in ${status.connectMs} ms"
            else -> ""
        }
        val wake = if (status.wakeMs > 0) " · last push wake ${status.wakeMs} ms" else ""
        val via = if (status.host.isNotEmpty()) " via ${status.host}:${status.port}" else ""
        transportLine.text = "Transport ${status.transport.label}$via$latency$wake"

        val tailscale = TailscaleNetwork.read(this)
        tailscalePill.text = tailscale.summary
        tailscaleButton.text = if (tailscale.connected) {
            "Tailscale on · ${tailscale.tailscaleAddress} (tap to open)"
        } else {
            "Tailscale is off — tap to open Tailscale"
        }
        accessibilityPill.text =
            if (PhoneAccessibilityService.isRunning()) "Accessibility on" else "Accessibility off"
        notificationsPill.text =
            if (PhoneNotificationListener.instance != null) "Notifications on" else "Notifications off"
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        batteryPill.text =
            if (power.isIgnoringBatteryOptimizations(packageName)) "Battery unrestricted"
            else "Battery optimized"
        connectButton.text = if (CompanionService.running) "Disconnect" else "Connect"

        fun mark(ok: Boolean) = if (ok) "✓" else "✗"
        checklistText.text = listOf(
            "${mark(PhoneAccessibilityService.isRunning())} Accessibility service (control + UI tree)",
            "${mark(PhoneAccessibilityService.isRunning())} Screen capture (accessibility screenshot)",
            "${mark(PhoneNotificationListener.instance != null)} Notification access",
            "${mark(power.isIgnoringBatteryOptimizations(packageName))} Battery optimization exempt",
            "${mark(settings.pushToken.isNotEmpty())} Push wake (FCM token registered)"
        ).joinToString("\n")

        val grantLines = ConsentStore(this).recentLines(8)
        grantLogText.text = if (grantLines.isEmpty()) "No unlock requests yet." else grantLines.joinToString("\n")
    }

    // MARK: - Actions

    private fun pair() {
        val code = codeField.text?.toString()?.trim().orEmpty()
        if (code.length < 6) {
            toast("Enter the 6-digit pairing code")
            return
        }
        pairButton.isEnabled = false
        pairButton.text = "Pairing…"
        Thread {
            val host = hostField.text?.toString()?.trim().orEmpty()
            val port = portField.text?.toString()?.toIntOrNull() ?: settings.relayPort
            val paired = if (host.isNotEmpty()) {
                RelayPairing.pair(host, port, code)?.let { RelayPairing.Paired(host, port, it) }
            } else {
                RelayPairing.discoverAndPair(this, code)
            }
            runOnUiThread {
                pairButton.isEnabled = true
                pairButton.text = "Pair with code"
                if (paired == null) {
                    toast("Could not pair. Is the relay running on this network?")
                } else {
                    hostField.setText(paired.host)
                    portField.setText(paired.port.toString())
                    tokenField.setText(paired.token)
                    save()
                    startRelay()
                    codeField.setText("")
                    toast("Paired with ${paired.host}")
                }
            }
        }.start()
    }

    private fun save() {
        settings.relayHost = hostField.text?.toString().orEmpty()
        settings.relayPort = portField.text?.toString()?.toIntOrNull() ?: 8765
        settings.token = tokenField.text?.toString().orEmpty()
        settings.autoStart = autoStartSwitch.isChecked
        settings.allowUnlock = allowUnlockSwitch.isChecked
        settings.wantsConnection = true
    }

    private fun startRelay() {
        settings.wantsConnection = true
        val intent = Intent(this, CompanionService::class.java)
        if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent) else startService(intent)
    }

    private fun openTailscale() {
        val intent = packageManager.getLaunchIntentForPackage("com.tailscale.ipn")
        if (intent != null) startActivity(intent) else toast("Tailscale is not installed")
    }

    private fun toast(text: String) {
        Toast.makeText(this, text, Toast.LENGTH_SHORT).show()
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()
}
