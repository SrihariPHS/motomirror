package com.srihari.motomirror

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure FCM wake-payload logic (protocol §2.7). No Firebase / Android
 * dependency — the check runs on the RemoteMessage.data map, so it is
 * unit-testable with plain JUnit. The receiver
 * (MotoMirrorMessagingService) only calls FcmWake.isWakeMessage; the
 * "start MirrorService on wake" step itself is not unit-testable here.
 */
class FcmWakeTest {

    @Test fun `wake message is recognised`() {
        assertTrue(FcmWake.isWakeMessage(mapOf("type" to "wake", "sender" to "motomirror-mac")))
        // Sender is informational: type alone decides.
        assertTrue(FcmWake.isWakeMessage(mapOf("type" to "wake")))
        assertTrue(FcmWake.isWakeMessage(mapOf("type" to "wake", "sender" to "something-else", "extra" to "1")))
    }

    @Test fun `any other type is ignored`() {
        assertFalse(FcmWake.isWakeMessage(mapOf("type" to "ping")))
        assertFalse(FcmWake.isWakeMessage(mapOf("type" to "hello")))
        assertFalse(FcmWake.isWakeMessage(mapOf("type" to "")))
        assertFalse(FcmWake.isWakeMessage(mapOf("sender" to "motomirror-mac")))
        assertFalse(FcmWake.isWakeMessage(emptyMap()))
    }

    @Test fun `wake check is exact and case-sensitive`() {
        assertFalse(FcmWake.isWakeMessage(mapOf("type" to "Wake")))
        assertFalse(FcmWake.isWakeMessage(mapOf("type" to "WAKE")))
        assertFalse(FcmWake.isWakeMessage(mapOf("type" to " wake")))
        assertFalse(FcmWake.isWakeMessage(mapOf("type" to "wake ")))
    }
}
