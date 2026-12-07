package com.srihari.motomirror.companion

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.InputType
import android.view.View
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast

/**
 * Pairing and control panel. The relay address and token are entered once;
 * after that the app reconnects by itself (and after a reboot if auto-start).
 */
class MainActivity : Activity() {
    private lateinit var settings: SettingsStore
    private lateinit var hostField: EditText
    private lateinit var portField: EditText
    private lateinit var tokenField: EditText
    private lateinit var autoStart: CheckBox
    private lateinit var statusView: TextView
    private val handler = Handler(Looper.getMainLooper())

    private val refresh = object : Runnable {
        override fun run() {
            renderStatus()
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
        autoStart.isChecked = settings.autoStart
        if (settings.isConfigured()) startService()
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }
    }

    override fun onResume() {
        super.onResume()
        handler.post(refresh)
    }

    override fun onPause() {
        super.onPause()
        handler.removeCallbacks(refresh)
    }

    private fun buildUI(): View {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(20), dp(20), dp(20))
        }
        column.addView(TextView(this).apply {
            text = getString(R.string.app_name)
            textSize = 24f
        })
        column.addView(TextView(this).apply {
            text = "A companion that lets your Mac control this phone over a relay, without wireless debugging or a cable. Enable the accessibility service, pair with the relay address and token, and leave the service running."
            textSize = 14f
            setPadding(0, dp(8), 0, dp(16))
        })

        hostField = field("Relay host", "e.g. 192.168.4.63 or 100.x.y.z", InputType.TYPE_CLASS_TEXT)
        portField = field("Relay port", "8765", InputType.TYPE_CLASS_NUMBER)
        tokenField = field("Pairing token", "token shown by motomirrorctl companion serve", InputType.TYPE_CLASS_TEXT)
        column.addView(labelled("Relay host", hostField))
        column.addView(labelled("Relay port", portField))
        column.addView(labelled("Pairing token", tokenField))

        autoStart = CheckBox(this).apply {
            text = "Reconnect after reboot"
            isChecked = true
        }
        column.addView(autoStart)

        column.addView(button("Discover relay on this network") {
            Thread {
                val found = RelayDiscovery.discover(this)
                runOnUiThread {
                    if (found != null) {
                        hostField.setText(found.first)
                        portField.setText(found.second.toString())
                    } else {
                        Toast.makeText(
                            this, "No relay found. Is motomirrorctl companion serve running?",
                            Toast.LENGTH_LONG
                        ).show()
                    }
                }
            }.start()
        })
        column.addView(button("Save and connect") {
            save()
            startService()
        })
        column.addView(button("Disconnect") {
            stopService(Intent(this, CompanionService::class.java))
        })
        column.addView(button("Enable accessibility service") {
            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        })
        column.addView(button("Allow notification access") {
            startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        })
        column.addView(button("Ignore battery optimization") {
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
        })

        statusView = TextView(this).apply {
            textSize = 14f
            setPadding(0, dp(16), 0, 0)
        }
        column.addView(statusView)

        return ScrollView(this).apply { addView(column) }
    }

    private fun renderStatus() {
        val accessibility = if (PhoneAccessibilityService.isRunning()) "on" else "off"
        val notifications = if (PhoneNotificationListener.instance != null) "on" else "off"
        statusView.text = """
            Relay: ${RelayClient.status}
            Accessibility: $accessibility
            Notifications: $notifications
            Target: ${settings.relayHost.ifEmpty { "not configured" }}:${settings.relayPort}
        """.trimIndent()
    }

    private fun save() {
        settings.relayHost = hostField.text.toString()
        settings.relayPort = portField.text.toString().toIntOrNull() ?: 8765
        settings.token = tokenField.text.toString()
        settings.autoStart = autoStart.isChecked
    }

    private fun startService() {
        val intent = Intent(this, CompanionService::class.java)
        if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent) else startService(intent)
    }

    private fun field(hint: String, defaultHint: String, type: Int): EditText =
        EditText(this).apply {
            this.hint = defaultHint
            inputType = type
            textSize = 14f
        }

    private fun labelled(label: String, field: EditText): View =
        LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, dp(8), 0, 0)
            addView(TextView(context).apply { text = label })
            addView(field)
        }

    private fun button(label: String, action: () -> Unit): Button =
        Button(this).apply {
            text = label
            setOnClickListener { action() }
        }

    private fun dp(value: Int): Int =
        (value * resources.displayMetrics.density).toInt()
}
