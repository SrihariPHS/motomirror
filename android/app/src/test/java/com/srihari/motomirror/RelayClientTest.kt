package com.srihari.motomirror

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.util.Base64

/**
 * Pure relay logic (protocol §2.8): relay_hello construction, relay URL
 * parsing/validation, handshake request/response, masked framing and
 * re-dial backoff. No Android or socket dependency — plain JUnit, same
 * pattern as FcmWakeTest. The live socket loop in [RelayClient] is not
 * unit-testable here (it needs a TLS socket); CI + a real relay cover it.
 */
class RelayClientTest {

    // ---- relay_hello ----

    @Test fun `relay hello is exactly the protocol frame`() {
        assertEquals(
            """{"type":"relay_hello","role":"phone","token":"tok123"}""",
            RelayConfig.relayHelloJson("tok123")
        )
    }

    @Test fun `relay hello escapes a token with quotes and backslashes`() {
        val json = RelayConfig.relayHelloJson("a\"b\\c")
        assertEquals("""{"type":"relay_hello","role":"phone","token":"a\"b\\c"}""", json)
        // And it parses back to the original token.
        val parsed = Json.parse(json) as JsonValue.Obj
        assertEquals("a\"b\\c", parsed.str("token"))
        assertEquals("phone", parsed.str("role"))
    }

    // ---- URL parsing / validation ----

    @Test fun `valid relay URL parses with default port and path`() {
        val e = RelayConfig.parse("wss://relay.example.com/mirror")!!
        assertEquals("relay.example.com", e.host)
        assertEquals(443, e.port)
        assertEquals("/mirror", e.path)
    }

    @Test fun `missing path defaults to mirror`() {
        assertEquals("/mirror", RelayConfig.parse("wss://relay.example.com")!!.path)
        assertEquals("/mirror", RelayConfig.parse("wss://relay.example.com/")!!.path)
    }

    @Test fun `explicit port is kept`() {
        val e = RelayConfig.parse("wss://relay.example.com:8443/mirror")!!
        assertEquals(8443, e.port)
    }

    @Test fun `scheme is case-insensitive and whitespace is trimmed`() {
        assertEquals("relay.example.com", RelayConfig.parse("  WSS://relay.example.com/mirror  ")!!.host)
    }

    @Test fun `absent or blank URL disables the relay`() {
        assertNull(RelayConfig.parse(null))
        assertNull(RelayConfig.parse(""))
        assertNull(RelayConfig.parse("   "))
        assertFalse(RelayConfig.isConfigured(""))
        assertFalse(RelayConfig.isConfigured(null))
    }

    @Test fun `non-wss schemes are rejected`() {
        assertNull(RelayConfig.parse("ws://relay.example.com/mirror"))
        assertNull(RelayConfig.parse("http://relay.example.com/mirror"))
        assertNull(RelayConfig.parse("https://relay.example.com/mirror"))
        assertNull(RelayConfig.parse("relay.example.com/mirror"))
    }

    @Test fun `missing host is rejected`() {
        assertNull(RelayConfig.parse("wss:///mirror"))
        assertNull(RelayConfig.parse("wss://"))
    }

    @Test fun `userinfo query and fragment are rejected`() {
        assertNull(RelayConfig.parse("wss://user:pass@relay.example.com/mirror"))
        assertNull(RelayConfig.parse("wss://relay.example.com/mirror?token=x"))
        assertNull(RelayConfig.parse("wss://relay.example.com/mirror#frag"))
    }

    @Test fun `any path other than mirror is rejected`() {
        assertNull(RelayConfig.parse("wss://relay.example.com/other"))
        assertNull(RelayConfig.parse("wss://relay.example.com/mirror/extra"))
    }

    @Test fun `malformed URL is rejected, not thrown`() {
        assertNull(RelayConfig.parse("wss://[::1"))
        assertNull(RelayConfig.parse("://bad"))
    }

    @Test fun `IPv6 host parses`() {
        val e = RelayConfig.parse("wss://[::1]/mirror")!!
        assertEquals("::1", e.host)
        assertEquals(443, e.port)
    }

    @Test fun `isConfigured is true only for a usable URL`() {
        assertTrue(RelayConfig.isConfigured("wss://relay.example.com/mirror"))
        assertFalse(RelayConfig.isConfigured("ws://relay.example.com/mirror"))
    }

    // ---- handshake ----

    @Test fun `handshake request has the upgrade headers`() {
        val endpoint = RelayConfig.parse("wss://relay.example.com/mirror")!!
        val req = RelayConfig.handshakeRequest(endpoint, "dGhlIHNhbXBsZSBub25jZQ==")
        assertTrue(req.startsWith("GET /mirror HTTP/1.1\r\n"))
        assertTrue(req.contains("Host: relay.example.com\r\n"))
        assertTrue(req.contains("Upgrade: websocket\r\n"))
        assertTrue(req.contains("Connection: Upgrade\r\n"))
        assertTrue(req.contains("Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"))
        assertTrue(req.contains("Sec-WebSocket-Version: 13\r\n"))
        assertTrue(req.endsWith("\r\n\r\n"))
    }

    @Test fun `handshake request includes a non-default port and brackets IPv6`() {
        val withPort = RelayConfig.parse("wss://relay.example.com:8443/mirror")!!
        assertTrue(RelayConfig.handshakeRequest(withPort, "k").contains("Host: relay.example.com:8443\r\n"))
        val v6 = RelayConfig.parse("wss://[::1]:8443/mirror")!!
        assertTrue(RelayConfig.handshakeRequest(v6, "k").contains("Host: [::1]:8443\r\n"))
    }

    @Test fun `handshake response is valid only on 101 with the right accept key`() {
        // RFC 6455 example key/accept pair.
        val key = "dGhlIHNhbXBsZSBub25jZQ=="
        val good = "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
        assertTrue(RelayConfig.isHandshakeResponseValid(good, key))
        // Wrong status.
        assertFalse(RelayConfig.isHandshakeResponseValid(
            good.replace("101 Switching Protocols", "200 OK"), key))
        // Wrong accept key.
        assertFalse(RelayConfig.isHandshakeResponseValid(
            good.replace("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "AAAAAAAAAAAAAAAAAAAAAAAAAAA="), key))
        // Missing accept header.
        assertFalse(RelayConfig.isHandshakeResponseValid(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n", key))
        // Empty / truncated response.
        assertFalse(RelayConfig.isHandshakeResponseValid("", key))
    }

    @Test fun `generated key is 16 random bytes base64`() {
        val decoded = Base64.getDecoder().decode(RelayConfig.generateKey())
        assertEquals(16, decoded.size)
    }

    // ---- masked framing (client frames MUST be masked, RFC 6455 §5.1) ----

    @Test fun `masked text frame has the mask bit and decodes to the payload`() {
        val raw = WsFrame.encodeMaskedText("""{"type":"relay_hello"}""")
        assertTrue("mask bit must be set", (raw[1].toInt() and 0x80) != 0)
        val frame = WsFrame.decode(ByteArrayInputStream(raw))!!
        assertTrue(frame.isText)
        assertEquals("""{"type":"relay_hello"}""", String(frame.payload, Charsets.UTF_8))
    }

    @Test fun `masked frame with a fixed mask is deterministic`() {
        val mask = byteArrayOf(0x37, 0xfa.toByte(), 0x21, 0x3d)
        val raw = WsFrame.encodeMasked(WsFrame.OP_TEXT, "Hello".toByteArray(), mask)
        // Second byte: FIN+TEXT is 0x81; masked length byte is 0x80|5 = 0x85,
        // then the 4 mask bytes, then "Hello" XOR the mask.
        assertEquals(0x81.toByte(), raw[0])
        assertEquals(0x85.toByte(), raw[1])
        assertEquals(0x37.toByte(), raw[2])
        assertEquals(0xfa.toByte(), raw[3])
        val frame = WsFrame.decode(ByteArrayInputStream(raw))!!
        assertEquals("Hello", String(frame.payload, Charsets.UTF_8))
    }

    @Test fun `masked binary frame round-trips at 16-bit and 64-bit lengths`() {
        for (size in listOf(300, 70_000)) {
            val payload = ByteArray(size) { (it % 251).toByte() }
            val frame = WsFrame.decode(ByteArrayInputStream(WsFrame.encodeMaskedBinary(payload)))!!
            assertTrue(frame.isBinary)
            assertEquals(size, frame.payload.size)
            assertEquals(payload[0], frame.payload[0])
            assertEquals(payload[size - 1], frame.payload[size - 1])
        }
    }

    // ---- backoff ----

    @Test fun `backoff doubles to a 30s cap`() {
        assertEquals(1_000L, RelayConfig.backoffDelayMs(0))
        assertEquals(2_000L, RelayConfig.backoffDelayMs(1))
        assertEquals(4_000L, RelayConfig.backoffDelayMs(2))
        assertEquals(8_000L, RelayConfig.backoffDelayMs(3))
        assertEquals(16_000L, RelayConfig.backoffDelayMs(4))
        assertEquals(30_000L, RelayConfig.backoffDelayMs(5))
        assertEquals(30_000L, RelayConfig.backoffDelayMs(6))
        assertEquals(30_000L, RelayConfig.backoffDelayMs(100))
    }

    @Test fun `backoff clamps a negative attempt to the first delay`() {
        assertEquals(1_000L, RelayConfig.backoffDelayMs(-1))
    }
}
