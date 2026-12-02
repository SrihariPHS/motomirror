package com.srihari.motomirror

import android.content.Context
import android.util.Log
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging

/**
 * Guarded Firebase access (protocol §2.7).
 *
 * FCM is inactive until the user configures Firebase: a google-services.json
 * bundled in the app (which runs the google-services plugin — see
 * app/build.gradle.kts) so that a default FirebaseApp exists. Without it
 * [FirebaseApp.getApps] is empty and every method here is a no-op; the app
 * builds, runs and pairs exactly as before, with direct connect as the
 * only wake path.
 *
 * All Firebase calls are wrapped in try/catch: FirebaseMessaging.getInstance()
 * throws IllegalStateException when no FirebaseApp is initialised, and the
 * token fetch can fail (no network, Play services unavailable). A failure
 * here is never fatal — the stored token is simply left as-is and the Mac
 * picks up a fresh token at the next hello, or none at all.
 */
object FcmManager {
    private const val TAG = "FcmManager"

    /** True only when a default FirebaseApp is initialised (i.e. Firebase is configured). */
    fun isConfigured(context: Context): Boolean {
        return try {
            FirebaseApp.getApps(context.applicationContext).isNotEmpty()
        } catch (e: Exception) {
            Log.w(TAG, "FirebaseApp check failed; treating FCM as unconfigured", e)
            false
        }
    }

    /**
     * Fetch the current FCM registration token and persist it in [PairingStore].
     * No-op when FCM is unconfigured. Asynchronous and failure-tolerant:
     * on failure the previously stored token (if any) is kept.
     *
     * Note: `FirebaseMessaging.token` (getToken) is deprecated in
     * firebase-messaging 26.x in favour of the new `register()` /
     * `onRegistered(installationId)` flow — but that flow delivers only a
     * Firebase installation ID, not the FCM registration token the Mac
     * needs to address this phone, so getToken() remains the way to obtain
     * it (protocol §2.7). The deprecation is suppressed deliberately.
     */
    @Suppress("DEPRECATION")
    fun fetchAndStoreToken(context: Context, store: PairingStore) {
        if (!isConfigured(context)) {
            Log.i(TAG, "FCM not configured (no google-services.json); skipping token fetch")
            return
        }
        try {
            FirebaseMessaging.getInstance().token.addOnCompleteListener { task ->
                try {
                    if (!task.isSuccessful) {
                        Log.w(TAG, "FCM token fetch failed", task.exception)
                        return@addOnCompleteListener
                    }
                    val token = task.result
                    if (token.isNullOrBlank()) {
                        Log.w(TAG, "FCM token fetch returned an empty token")
                        return@addOnCompleteListener
                    }
                    if (token != store.getFcmToken()) {
                        store.setFcmToken(token)
                        Log.i(TAG, "FCM token stored (rotated or first fetch)")
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "storing FCM token failed", e)
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "FCM token fetch failed", e)
        }
    }
}
