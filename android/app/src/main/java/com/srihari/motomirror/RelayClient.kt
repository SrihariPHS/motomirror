package com.srihari.motomirror

import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.IOException
import java.net.URI
import java.util.Base64
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLParameters
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import kotlin.math.min

/**
 * Relay transport (protocol §2.8, phase 4): the phone dials OUT to the
 * user's relay server at wss://<relay-host>/mirror so the Mac can reach
 * it when they are not on the same network and Tailscale is not available.
 * No new dependencies: the TLS socket is javax.net.ssl, the HTTP Upgrade
 * handshake and framing reuse [WsFrame].
 *
 * The relay is transparent after pairing: the first text frame MUST be
 * relay_hello ({"type":"relay_hello","role":"phone","token":"<pairing
 * token>"}); the relay never forwards it, it pairs this connection with
 * the Mac's by SHA-256(token), and every later frame is forwarded
 * unchanged. From then on the phone and the Mac speak
 * motomirror-companion/1 exactly as on a direct WebSocket — frames from
 * the relay go through the SAME dispatch as a direct socket
 * ([CompanionServer.handleRelayText]) and replies go back through the
 * relay ([CompanionServer.RelaySink]).
 *
 * The relay URL is configured by the user, never hardcoded: it comes from
 * BuildConfig.RELAY_URL, read at build time from android/relay.properties
 * (gitignored; see relay.properties.example). Absent = relay disabled and
 * this client is never started. The client only dials while the phone is
 * paired: [MirrorService] starts it when a pairing token exists, and
 * [CompanionServer] tells the service when a fresh token is issued at
 * pairing time so the relay can dial without a service restart.
 *
 * Frames the phone sends MUST be masked (RFC 6455 §5.1 — the relay's
 * nhooyr/websocket server rejects unmasked client frames), so all
 * outbound frames use [WsFrame.encodeMasked]; inbound frames are read
 * with [WsFrame.readMessage] as on the direct path. A dropped connection
 * is re-dialled with backoff ([RelayConfig.backoffDelayMs]); a session
 * that connected resets the backoff, so a stable relay re-dials quickly
 * after a blip.
 */
object RelayConfig {
    const val RELAY_PATH = "/mirror"
    const val MAX_BACKOFF_MS = 30_000L

    data class Endpoint(val host: String, val port: Int, val path: String = RELAY_PATH) {
        /** Host as it appears in the HTTP Host header (IPv6 in brackets, port when non-default). */
        fun hostHeader(): String {
            val h = if (host.contains(":")) "[$host]" else host
            return if (port == 443) h else "$h:$port"
        }
    }

    /**
     * Parse + validate a relay URL. Returns null (relay disabled) for a
     * blank/absent URL or anything that is not exactly
     * `wss://<host>[:port][/mirror]` — `ws://`/http, a missing host, a
     * userinfo part, a query/fragment, or any other path are all rejected
     * rather than silently dialled. An absent path (or `/`) means /mirror.
     */
    fun parse(url: String?): Endpoint? {
        val raw = url?.trim()
        if (raw.isNullOrEmpty()) return null
        val uri = try { URI(raw) } catch (_: Exception) {
            // Deliberately no Log here: this runs in plain-JVM unit tests
            // too, where android.util.Log is a stub that throws.
            return null
        }
        if (!uri.scheme.equals("wss", ignoreCase = true)) return null
        if (uri.rawUserInfo != null || uri.rawQuery != null || uri.fragment != null) return null
        // java.net.URI keeps IPv6 brackets in getHost(); strip them so
        // the host is bare for the TLS connect and hostHeader() adds
        // exactly one pair of brackets back.
        val host = uri.host?.takeIf { it.isNotBlank() }?.removeSurrounding("[", "]") ?: return null
        val port = if (uri.port == -1) 443 else uri.port
        if (port !in 1..65535) return null
        val path = uri.rawPath ?: ""
        if (path != "" && path != "/" && path != RELAY_PATH) return null
        return Endpoint(host, port)
    }

    /** True when a usable relay URL is configured. */
    fun isConfigured(url: String?): Boolean = parse(url) != null

    /**
     * The first text frame on a relay connection (protocol §2.8):
     * {"type":"relay_hello","role":"phone","token":"<pairing token>"}.
     * Built with the dependency-free [Json] serialiser so the token is
     * escaped exactly as in every other protocol message.
     */
    fun relayHelloJson(token: String): String = Json.stringify(Json.obj(
        "type" to Json.str("relay_hello"),
        "role" to Json.str("phone"),
        "token" to Json.str(token)
    ))

    /** 16 random bytes, base64 — the Sec-WebSocket-Key for the HTTP Upgrade handshake. */
    fun generateKey(): String {
        val bytes = ByteArray(16)
        java.security.SecureRandom().nextBytes(bytes)
        return Base64.getEncoder().encodeToString(bytes)
    }

    /** The HTTP Upgrade request for [endpoint] with the given client key. */
    fun handshakeRequest(endpoint: Endpoint, key: String): String =
        "GET ${endpoint.path} HTTP/1.1\r\n" +
            "Host: ${endpoint.hostHeader()}\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Key: $key\r\n" +
            "Sec-WebSocket-Version: 13\r\n\r\n"

    /**
     * True only when an HTTP Upgrade response is `101 Switching Protocols`
     * with the expected Sec-WebSocket-Accept for [clientKey]. Pure string
     * check, unit-tested; the caller reads the raw header text.
     */
    fun isHandshakeResponseValid(responseText: String, clientKey: String): Boolean {
        val lines = responseText.split("\r\n")
        val statusLine = lines.firstOrNull() ?: return false
        if (!statusLine.contains(" 101 ")) return false
        val accept = lines.firstOrNull { it.startsWith("Sec-WebSocket-Accept:", ignoreCase = true) }
            ?.substringAfter(":", "")?.trim() ?: return false
        return accept == WsFrame.acceptKey(clientKey)
    }

    /**
     * Re-dial backoff for consecutive failures (attempt 0 = first retry):
     * 1 s, 2 s, 4 s, 8 s, 16 s, then capped at 30 s.
     */
    fun backoffDelayMs(attempt: Int): Long {
        val a = attempt.coerceAtLeast(0)
        return min(MAX_BACKOFF_MS, 1_000L shl min(a, 5))
    }
}

class RelayClient(
    private val server: CompanionServer,
    private val tokenProvider: () -> String?,
    private val endpoint: RelayConfig.Endpoint,
    private val socketFactory: SSLSocketFactory = SSLSocketFactory.getDefault() as SSLSocketFactory
) {
    companion object {
        private const val TAG = "RelayClient"
        private const val MAX_HANDSHAKE_BYTES = 8192
    }

    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private val running = AtomicBoolean(false)
    private var loopJob: Job? = null
    @Volatile private var socket: SSLSocket? = null

    fun start() {
        if (!running.getAndSet(true)) {
            loopJob = scope.launch { runLoop() }
            Log.i(TAG, "relay client started: ${endpoint.host}:${endpoint.port}${endpoint.path}")
        }
    }

    fun stop() {
        running.set(false)
        loopJob?.cancel()
        try { socket?.close() } catch (_: Exception) {}
        socket = null
        scope.cancel()
    }

    private suspend fun runLoop() {
        var failures = 0
        while (running.get()) {
            val connected = try {
                runSession()
            } catch (e: Exception) {
                if (!running.get()) break
                Log.w(TAG, "relay session failed: ${e.message}")
                false
            }
            if (!running.get()) break
            // A session that connected resets the backoff; consecutive
            // failures grow it. A dropped live session re-dials after 1 s.
            failures = if (connected) 0 else failures + 1
            val waitMs = if (connected) 1_000L else RelayConfig.backoffDelayMs(failures - 1)
            Log.i(TAG, "re-dialling relay in ${waitMs}ms")
            delay(waitMs)
        }
    }

    /**
     * One relay session: TLS + HTTP Upgrade, relay_hello, then bridge
     * frames until the connection drops. Returns true when the handshake
     * succeeded (the session lived, however briefly); false when it
     * never connected — e.g. no pairing token yet, so do not dial. Throws
     * on connect/handshake failure (caller backs off and retries).
     */
    private suspend fun runSession(): Boolean {
        val token = tokenProvider()
        if (token.isNullOrBlank()) {
            // No pairing token yet (unpaired phone): do not dial. The
            // loop re-checks with backoff, and MirrorService starts the
            // client when a token is issued at pairing time.
            Log.i(TAG, "relay configured but phone is not paired; waiting for a pairing token")
            return false
        }
        val sock = connectTls()
        socket = sock
        try {
            val input = BufferedInputStream(sock.inputStream)
            val out = BufferedOutputStream(sock.outputStream)
            val writeLock = Any()
            fun sendMasked(bytes: ByteArray) {
                synchronized(writeLock) {
                    WsFrame.write(out, bytes)
                }
            }
            val key = RelayConfig.generateKey()
            synchronized(writeLock) {
                out.write(RelayConfig.handshakeRequest(endpoint, key).toByteArray(Charsets.US_ASCII))
                out.flush()
            }
            val header = readHandshakeHeader(input)
                ?: throw IOException("relay closed during WebSocket handshake")
            if (!RelayConfig.isHandshakeResponseValid(header, key)) {
                throw IOException("relay WebSocket handshake failed")
            }
            // Register the outbound sink BEFORE sending relay_hello so
            // nothing dispatched from here can miss its reply path, then
            // announce ourselves — the relay pairs by token from here on.
            server.relaySink = object : CompanionServer.RelaySink {
                override fun sendText(text: String) = sendMasked(WsFrame.encodeMaskedText(text))
                override fun sendBinary(payload: ByteArray) = sendMasked(WsFrame.encodeMaskedBinary(payload))
            }
            server.onRelayConnected()
            sendMasked(WsFrame.encodeMaskedText(RelayConfig.relayHelloJson(token)))
            Log.i(TAG, "relay connected, hello sent; waiting for Mac")
            readLoop(input, ::sendMasked)
            return true
        } finally {
            server.relaySink = null
            server.onRelayDisconnected()
            try { sock.close() } catch (_: Exception) {}
            if (socket === sock) socket = null
        }
    }

    /** Read frames from the relay until it closes; dispatch text frames, answer pings. */
    private suspend fun readLoop(input: BufferedInputStream, sendMasked: (ByteArray) -> Unit) {
        while (running.get()) {
            val frame = try {
                WsFrame.readMessage(input) { ctrl ->
                    if (ctrl is WsFrame.Control.Ping) {
                        try { sendMasked(WsFrame.encodeMasked(WsFrame.OP_PONG, ctrl.payload)) } catch (_: Exception) {}
                    }
                }
            } catch (e: WsFrame.CloseReceived) {
                Log.i(TAG, "relay closed: ${e.code} ${e.reason}")
                break
            } catch (e: WsFrame.ProtocolError) {
                Log.w(TAG, "relay protocol error, closing: ${e.message}")
                break
            }
            if (frame == null) break // Clean EOF.
            if (frame.isText) {
                val text = String(frame.payload, Charsets.UTF_8)
                val reply = server.handleRelayText(text)
                if (reply != null) {
                    try { sendMasked(WsFrame.encodeMaskedText(reply)) } catch (_: Exception) { break }
                }
                if (server.isAuthFailureReply(reply)) {
                    // Protocol §1: phone closes on auth failure. Drop this
                    // relay session; the loop re-dials, and the Mac can
                    // pair / retry hello over a fresh session.
                    Log.w(TAG, "relay session ended: auth failure (not_authorized)")
                    break
                }
            } else if (frame.isBinary) {
                // The Mac never sends binary frames in v1; ignore (protocol §1).
                Log.i(TAG, "ignoring relay binary frame (${frame.payload.size} bytes)")
            }
        }
    }

    /** TLS connect to the relay host. Throws on failure (caller backs off and retries). */
    private fun connectTls(): SSLSocket {
        val sock = socketFactory.createSocket(endpoint.host, endpoint.port) as SSLSocket
        try {
            sock.tcpNoDelay = true
            // Verify the certificate is for the relay host (HTTPS endpoint
            // identification). Best effort: a device that rejects the
            // algorithm still gets TLS, just without hostname checking.
            try {
                val params = SSLParameters()
                params.endpointIdentificationAlgorithm = "HTTPS"
                sock.sslParameters = params
            } catch (e: Exception) {
                Log.w(TAG, "hostname verification unavailable: ${e.message}")
            }
            sock.startHandshake()
            return sock
        } catch (e: Exception) {
            try { sock.close() } catch (_: Exception) {}
            throw e
        }
    }

    /**
     * Read the HTTP Upgrade response headers from [input] — the SAME
     * buffered stream the frame reader then uses, so no bytes are lost.
     * Returns the raw header text, or null on EOF before the blank line.
     */
    private fun readHandshakeHeader(input: BufferedInputStream): String? {
        val header = StringBuilder()
        while (header.length < MAX_HANDSHAKE_BYTES) {
            val b = input.read()
            if (b == -1) return null
            header.append(b.toChar())
            if (header.length >= 4 && header.substring(header.length - 4) == "\r\n\r\n") break
        }
        return header.toString()
    }
}
