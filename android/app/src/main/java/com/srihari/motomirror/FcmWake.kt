package com.srihari.motomirror

/**
 * Pure FCM wake-payload logic (protocol §2.7).
 *
 * The Mac sends a data-only FCM message:
 *   {"message": {"token": "<fcm token>",
 *                "data": {"type": "wake", "sender": "motomirror-mac"},
 *                "android": {"priority": "high"}}}
 *
 * Deliberately free of any Firebase / Android dependency so it is
 * unit-testable with plain JUnit (FcmWakeTest). The Firebase-touching
 * receiver ([MotoMirrorMessagingService]) calls [isWakeMessage] and does
 * nothing else with the payload.
 */
object FcmWake {
    /** The data["type"] value that means "start the listening service". */
    const val WAKE_TYPE = "wake"

    /** Expected data["sender"] of a wake message (informational; not checked). */
    const val WAKE_SENDER = "motomirror-mac"

    /**
     * True only when the FCM data map is a wake message: data["type"] == "wake".
     * Any other type — or a missing type — is ignored (logged by the receiver).
     * The check is exact and case-sensitive: "Wake" is not a wake message.
     */
    fun isWakeMessage(data: Map<String, String>): Boolean = data["type"] == WAKE_TYPE
}
