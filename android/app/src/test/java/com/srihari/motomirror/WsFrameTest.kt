package com.srihari.motomirror

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream

class WsFrameTest {

    @Test fun `accept key matches RFC6455 example`() {
        // RFC 6455 §1.3 example.
        assertEquals("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
            WsFrame.acceptKey("dGhlIHNhbXBsZSBub25jZQ=="))
    }

    @Test fun `text frame round-trips`() {
        val bytes = WsFrame.encodeText("""{"type":"ping","t":123}""")
        val frame = WsFrame.decode(ByteArrayInputStream(bytes))!!
        assertTrue(frame.isText)
        assertEquals("""{"type":"ping","t":123}""", String(frame.payload, Charsets.UTF_8))
    }

    @Test fun `binary frame round-trips with 16-bit length`() {
        val payload = ByteArray(300) { it.toByte() }
        val frame = WsFrame.decode(ByteArrayInputStream(WsFrame.encodeBinary(payload)))!!
        assertTrue(frame.isBinary)
        assertEquals(300, frame.payload.size)
    }

    @Test fun `binary frame round-trips with 64-bit length`() {
        val payload = ByteArray(70_000) { (it % 251).toByte() }
        val frame = WsFrame.decode(ByteArrayInputStream(WsFrame.encodeBinary(payload)))!!
        assertEquals(70_000, frame.payload.size)
    }

    @Test fun `masked client frame is unmasked`() {
        // Client frame: FIN+TEXT, masked, len 5, mask 37 fa 21 3d, "Hello" masked.
        val raw = byteArrayOf(
            0x81.toByte(), 0x85.toByte(), 0x37.toByte(), 0xfa.toByte(), 0x21.toByte(), 0x3d.toByte(),
            0x7f.toByte(), 0x9f.toByte(), 0x4d.toByte(), 0x51.toByte(), 0x58.toByte()
        )
        val frame = WsFrame.decode(ByteArrayInputStream(raw))!!
        assertEquals("Hello", String(frame.payload, Charsets.UTF_8))
    }

    @Test fun `fragmented text message is reassembled`() {
        val out = ByteArrayOutputStream()
        out.write(WsFrame.encode(WsFrame.OP_TEXT, "Hel".toByteArray(), fin = false))
        out.write(WsFrame.encode(WsFrame.OP_CONTINUATION, "lo".toByteArray(), fin = true))
        val msg = WsFrame.readMessage(ByteArrayInputStream(out.toByteArray()))!!
        assertEquals("Hello", String(msg.payload, Charsets.UTF_8))
    }

    @Test fun `continuation without a message is rejected`() {
        try {
            WsFrame.decode(ByteArrayInputStream(WsFrame.encode(WsFrame.OP_CONTINUATION, byteArrayOf(1), fin = true)))
            // decode alone returns the raw frame; readMessage must reject it.
            WsFrame.readMessage(ByteArrayInputStream(WsFrame.encode(WsFrame.OP_CONTINUATION, byteArrayOf(1), fin = true)))
            fail("expected ProtocolError")
        } catch (e: WsFrame.ProtocolError) {
            assertTrue(e.message!!.contains("continuation"))
        }
    }

    @Test fun `reserved opcode is rejected`() {
        try {
            WsFrame.decode(ByteArrayInputStream(byteArrayOf(0x83.toByte(), 0x00)))
            fail("expected ProtocolError")
        } catch (e: WsFrame.ProtocolError) {
            assertTrue(e.message!!.contains("reserved opcode"))
        }
    }

    @Test fun `oversize text frame is rejected`() {
        val payload = ByteArray(WsFrame.MAX_TEXT_BYTES + 1)
        try {
            WsFrame.decode(ByteArrayInputStream(WsFrame.encodeText(String(payload, Charsets.ISO_8859_1))))
            fail("expected ProtocolError")
        } catch (e: WsFrame.ProtocolError) {
            assertTrue(e.message!!.contains("size limit"))
        }
    }

    @Test fun `oversize binary frame is rejected`() {
        val payload = ByteArray(WsFrame.MAX_BINARY_BYTES + 1)
        try {
            WsFrame.decode(ByteArrayInputStream(WsFrame.encodeBinary(payload)))
            fail("expected ProtocolError")
        } catch (e: WsFrame.ProtocolError) {
            assertTrue(e.message!!.contains("size limit"))
        }
    }

    @Test fun `ping is delivered as control, pong is ignored`() {
        val out = ByteArrayOutputStream()
        out.write(WsFrame.encodePing("hi".toByteArray()))
        out.write(WsFrame.encodeText("done"))
        var pinged = false
        val msg = WsFrame.readMessage(ByteArrayInputStream(out.toByteArray())) { pinged = true }
        assertTrue(pinged)
        assertEquals("done", String(msg!!.payload, Charsets.UTF_8))
    }

    @Test fun `close frame throws CloseReceived`() {
        try {
            WsFrame.readMessage(ByteArrayInputStream(WsFrame.encodeClose(1000, "bye")))
            fail("expected CloseReceived")
        } catch (e: WsFrame.CloseReceived) {
            assertEquals(1000, e.code)
        }
    }

    @Test fun `EOF before any frame returns null`() {
        assertNull(WsFrame.readMessage(ByteArrayInputStream(ByteArray(0))))
    }
}
