package com.srihari.motomirror

import android.content.pm.ServiceInfo
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Foreground-service type selection (MirrorService).
 *
 * Idle must be DATA_SYNC: Android 14 throws a SecurityException when a
 * mediaProjection foreground service is started before the user has granted
 * screen capture (no MediaProjection exists yet), which crashed the app on
 * launch. The service only becomes a mediaProjection service while a mirror
 * is actually running. Pure function of the mirroring flag, so it is
 * unit-testable with plain JUnit (ServiceInfo constants resolve against
 * android.jar at compile time; no framework call runs).
 */
class ForegroundTypeTest {

    @Test fun `idle service is dataSync`() {
        assertEquals(
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
            mirrorForegroundServiceType(false)
        )
    }

    @Test fun `mirroring service is mediaProjection`() {
        assertEquals(
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
            mirrorForegroundServiceType(true)
        )
    }

    @Test fun `the two types differ`() {
        assertEquals(false,
            mirrorForegroundServiceType(false) == mirrorForegroundServiceType(true))
    }
}
