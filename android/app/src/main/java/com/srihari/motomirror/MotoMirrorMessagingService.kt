package com.srihari.motomirror

import android.util.Log
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

/**
 * FCM push wake (protocol §2.7, phase 4).
 *
 * The phone runs no listening service until the Mac calls it: a
 * high-priority data-only FCM message wakes it. On a wake message this
 * service starts [MirrorService] as a foreground service — the same
 * [MirrorService.start] used at boot — and the Mac then connects over the
 * ordinary direct WebSocket. Starting the service when it is already
 * running is a harmless re-assert. FCM carries no control or media
 * traffic; everything else still flows over the direct WebSocket.
 *
 * Declared in AndroidManifest.xml with the MESSAGING_EVENT intent filter
 * (exported=false). The service is only ever invoked by Firebase; with no
 * google-services.json bundled, Firebase is uninitialised and this service
 * never receives anything — FCM is simply inactive.
 */
class MotoMirrorMessagingService : FirebaseMessagingService() {
    companion object {
        private const val TAG = "MotoMirrorMessagingService"
    }

    override fun onMessageReceived(message: RemoteMessage) {
        val data: Map<String, String> = message.data
        if (FcmWake.isWakeMessage(data)) {
            Log.i(TAG, "FCM wake received (sender=${data["sender"]}); starting MirrorService")
            try {
                // High-priority data messages grant the app the background
                // foreground-service-start exemption while handling them
                // (protocol §2.7), so this start is allowed even from Doze.
                MirrorService.start(applicationContext)
            } catch (e: Exception) {
                Log.e(TAG, "failed to start MirrorService on FCM wake", e)
            }
        } else {
            Log.i(TAG, "ignoring FCM message with type=${data["type"]}")
        }
    }

    // Note: onNewToken is deprecated in firebase-messaging 26.x in favour
    // of onRegistered(installationId) — but that callback delivers only an
    // installation ID, not the registration token, so onNewToken stays:
    // it is how a rotated token reaches PairingStore (protocol §2.7).
    // The base implementation still dispatches to it; the deprecation is
    // suppressed deliberately, not ignored.
    @Deprecated(
        "onNewToken is deprecated in firebase-messaging 26.x; kept " +
        "because onRegistered delivers only an installation ID, not the " +
        "FCM registration token (protocol §2.7)."
    )
    @Suppress("DEPRECATION")
    override fun onNewToken(token: String) {
        super.onNewToken(token)
        // Persist the rotated token; the Mac picks it up at the next hello
        // (protocol §2.1) — no push to the Mac is sent from here.
        try {
            PairingStore(applicationContext).setFcmToken(token)
            Log.i(TAG, "FCM token rotated; stored for the next hello")
        } catch (e: Exception) {
            Log.e(TAG, "failed to store rotated FCM token", e)
        }
    }
}
