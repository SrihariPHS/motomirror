package com.srihari.motomirror

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingAndBinaryTest {

    @Test fun `pairing code format`() {
        assertTrue(PairingCode.isValidFormat("482916"))
        assertTrue(PairingCode.isValidFormat("004821")) // leading zeroes valid
        assertFalse(PairingCode.isValidFormat("48291"))
        assertFalse(PairingCode.isValidFormat("4829161"))
        assertFalse(PairingCode.isValidFormat("48291a"))
        assertFalse(PairingCode.isValidFormat(""))
        assertFalse(PairingCode.isValidFormat(null))
    }

    @Test fun `generated code is six digits`() {
        repeat(20) { assertTrue(PairingCode.isValidFormat(PairingCode.generate())) }
    }

    @Test fun `code expires after five minutes`() {
        val issued = 1_000_000L
        assertFalse(PairingCode.isExpired(issued, issued + PairingCode.VALIDITY_MS - 1))
        assertTrue(PairingCode.isExpired(issued, issued + PairingCode.VALIDITY_MS))
        assertTrue(PairingCode.matches("123456", "123456", issued, issued + 60_000))
        assertFalse(PairingCode.matches("123456", "123456", issued, issued + PairingCode.VALIDITY_MS))
        assertFalse(PairingCode.matches("654321", "123456", issued, issued + 60_000))
        assertFalse(PairingCode.matches("12345", "123456", issued, issued + 60_000))
    }

    @Test fun `pairing token is 32 random bytes base64url`() {
        val t = PairingToken.generate()
        // 32 bytes → 43 base64url chars, no padding.
        assertEquals(43, t.length)
        assertTrue(t.matches(Regex("[A-Za-z0-9_-]+")))
        assertTrue(PairingToken.generate() != t)
    }

    @Test fun `video binary frame header parses`() {
        val nal = byteArrayOf(0, 0, 0, 1, 0x67, 0x64, 0, 40)
        val frame = BinaryFrame.video(1042, true, nal)
        assertEquals(0x01.toByte(), frame[0])
        assertEquals(1042L, BinaryFrame.u32be(frame, 1))
        assertEquals(1, frame[5].toInt())
        val parsed = BinaryFrame.parse(frame)
        assertEquals(0x01.toByte(), parsed.kind)
        assertEquals(1, parsed.header[4].toInt()) // flags byte
        assertEquals(nal.size, parsed.payload.size)
        // P-frame flags 0.
        val p = BinaryFrame.parse(BinaryFrame.video(1059, false, nal))
        assertEquals(0, p.header[4].toInt())
    }

    @Test fun `screenshot binary frame header parses`() {
        val png = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47)
        val frame = BinaryFrame.screenshot(1080, 2400, png)
        assertEquals(0x03.toByte(), frame[0])
        assertEquals(1080L, BinaryFrame.u32be(frame, 1))
        assertEquals(2400L, BinaryFrame.u32be(frame, 5))
        val parsed = BinaryFrame.parse(frame)
        assertEquals(0x03.toByte(), parsed.kind)
        assertEquals(4, parsed.payload.size)
    }

    @Test fun `unknown binary kind is parsed not fatal`() {
        val parsed = BinaryFrame.parse(byteArrayOf(0x09, 1, 2, 3))
        assertEquals(0x09.toByte(), parsed.kind)
        assertEquals(3, parsed.payload.size)
    }

    @Test fun `binary frame size limit enforced`() {
        try {
            BinaryFrame.parse(ByteArray(BinaryFrame.MAX_BYTES + 1) { 0x01 })
            org.junit.Assert.fail("expected exception")
        } catch (_: IllegalArgumentException) { }
    }

    @Test fun `short video frame rejected`() {
        try {
            BinaryFrame.parse(byteArrayOf(0x01, 0, 0))
            org.junit.Assert.fail("expected exception")
        } catch (_: IllegalArgumentException) { }
    }

    @Test fun `video encoder target size preserves aspect and is even`() {
        val enc = VideoEncoder()
        // 1080x2400 screen, cap 720 → 324x720.
        val s = enc.targetSize(1080, 2400, 720)
        assertEquals(720, s.height)
        assertTrue(s.width % 2 == 0)
        assertTrue(s.width <= 720)
        // 1080x2400 screen, cap 1920 → long edge 2400 scales by 0.8.
        val s2 = enc.targetSize(1080, 2400, 1920)
        assertEquals(864, s2.width)
        assertEquals(1920, s2.height)
        // Cap above the native long edge keeps native size.
        val s3 = enc.targetSize(720, 1280, 1920)
        assertEquals(720, s3.width)
        assertEquals(1280, s3.height)
        try {
            enc.targetSize(1080, 2400, 1000)
            org.junit.Assert.fail("expected exception")
        } catch (_: IllegalArgumentException) { }
    }
}
