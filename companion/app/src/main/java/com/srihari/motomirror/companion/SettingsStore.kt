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

    /// A token is enough to start: the relay host can be discovered over Bonjour.
    fun isConfigured(): Boolean = token.isNotEmpty()
}
