package com.srihari.motomirror

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import java.util.UUID

/**
 * Pairing token + stable device id storage.
 *
 * Token: EncryptedSharedPreferences (androidx.security:security-crypto).
 * If that ever fails to initialise on a device (e.g. keystore unavailable),
 * falls back to plain SharedPreferences and records [usedEncrypted] = false
 * so the UI can warn — the token is a LAN-only bearer token, but the
 * fallback is a known limitation, not silent (see android/README.md).
 *
 * Device id: stable per install, UUID persisted in plain prefs
 * (not secret; it is advertised in the NSD TXT record as `id=`).
 */
class PairingStore(context: Context) {
    private val appContext = context.applicationContext
    var usedEncrypted: Boolean = true
        private set

    private val prefs: SharedPreferences = try {
        val masterKey = MasterKey.Builder(appContext)
            .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
            .build()
        EncryptedSharedPreferences.create(
            appContext, "motomirror_pairing", masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
        )
    } catch (e: Exception) {
        usedEncrypted = false
        appContext.getSharedPreferences("motomirror_pairing_fallback", Context.MODE_PRIVATE)
    }

    private val plain: SharedPreferences =
        appContext.getSharedPreferences("motomirror_device", Context.MODE_PRIVATE)

    fun getToken(): String? = prefs.getString("token", null)
    fun setToken(token: String) { prefs.edit().putString("token", token).apply() }
    fun clearToken() { prefs.edit().remove("token").apply() }
    fun isPaired(): Boolean = getToken() != null

    fun deviceId(): String {
        var id = plain.getString("device_id", null)
        if (id == null) {
            id = "moto-${UUID.randomUUID().toString().take(8)}"
            plain.edit().putString("device_id", id).apply()
        }
        return id
    }
}
