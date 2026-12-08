package com.srihari.motomirror.companion

import android.content.Context
import android.content.SharedPreferences

class SettingsStore(context: Context) {
    private val prefs: SharedPreferences =
        context.getSharedPreferences("companion", Context.MODE_PRIVATE)

    var relayHost: String
        get() = prefs.getString("relayHost", "") ?: ""
        set(value) { prefs.edit().putString("relayHost", value.trim()).apply() }

    var relayPort: Int
        get() = prefs.getInt("relayPort", 8765)
        set(value) { prefs.edit().putInt("relayPort", value).apply() }

    var token: String
        get() = prefs.getString("token", "") ?: ""
        set(value) { prefs.edit().putString("token", value.trim()).apply() }

    var autoStart: Boolean
        get() = prefs.getBoolean("autoStart", true)
        set(value) { prefs.edit().putBoolean("autoStart", value).apply() }

    /// Consent gate: agents may only ask the lock screen to come up when this is on.
    var allowUnlock: Boolean
        get() = prefs.getBoolean("allowUnlock", true)
        set(value) { prefs.edit().putBoolean("allowUnlock", value).apply() }

    /// False after the user presses Disconnect, so the activity does not reconnect behind their back.
    var wantsConnection: Boolean
        get() = prefs.getBoolean("wantsConnection", true)
        set(value) { prefs.edit().putBoolean("wantsConnection", value).apply() }

    /// FCM registration token, empty until Firebase is configured on the phone.
    var pushToken: String
        get() = prefs.getString("pushToken", "") ?: ""
        set(value) { prefs.edit().putString("pushToken", value.trim()).apply() }

    /// Wall-clock time the last wake push arrived; RelayClient turns the
    /// successful reconnect into a push-to-connected measurement.
    var pendingWakeAtMs: Long
        get() = prefs.getLong("pendingWakeAtMs", 0)
        set(value) { prefs.edit().putLong("pendingWakeAtMs", value).apply() }

    var lastWakeMs: Long
        get() = prefs.getLong("lastWakeMs", 0)
        set(value) { prefs.edit().putLong("lastWakeMs", value).apply() }

    /// A token is enough to start: the relay host can be discovered over Bonjour.
    fun isConfigured(): Boolean = token.isNotEmpty()
}
