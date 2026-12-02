package com.srihari.motomirror

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.Base64
import kotlin.math.min

/**
 * Hand-rolled WebSocket framing (RFC 6455) — zero dependencies.
 * Server side of ws://<phone>:17431/mirror, protocol motomirror-companion/1.
 *
 * Limits (COMPANION-PROTOCOL.md §1): text frames max 64 KiB, binary max 4 MiB.
 * Oversize / malformed frames are protocol errors: the socket is closed.
 */
object WsFrame {
    const val MAX_TEXT_BYTES = 64 * 1024
    const val MAX_BINARY_BYTES = 4 * 1024 * 1024
    const val OP_CONTINUATION = 0
    const val OP_TEXT = 1
    const val OP_BINARY = 2
    const val OP_CLOSE = 8
    const val OP_PING = 9
    const val OP_PONG = 10

    data class Frame(val fin: Boolean, val opcode: Int, val payload: ByteArray) {
        val isText get() = opcode == OP_TEXT
        val isBinary get() = opcode == OP_BINARY
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is Frame) return false
            return fin == other.fin && opcode == other.opcode && payload.contentEquals(other.payload)
        }
        override fun hashCode(): Int = 31 * (31 * fin.hashCode() + opcode) + payload.contentHashCode()
    }

    class ProtocolError(message: String) : Exception(message)

    /** Sec-WebSocket-Accept for the HTTP Upgrade handshake. */
    fun acceptKey(clientKey: String): String {
        val sha1 = MessageDigest.getInstance("SHA-1")
        val hash = sha1.digest((clientKey.trim() + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray(Charsets.US_ASCII))
        return Base64.getEncoder().encodeToString(hash)
    }

    /** Encode one frame. Server frames are never masked (RFC 6455 §5.1). */
    fun encode(opcode: Int, payload: ByteArray, fin: Boolean = true): ByteArray {
        val out = ByteArrayOutputStream()
        out.write((if (fin) 0x80 else 0x00) or (opcode and 0x0F))
        val len = payload.size
        when {
            len < 126 -> out.write(len)
            len <= 0xFFFF -> { out.write(126); out.write(len shr 8); out.write(len and 0xFF) }
            else -> {
                out.write(127)
                for (i in 7 downTo 0) out.write((len.toLong() shr (8 * i)).toInt() and 0xFF)
            }
        }
        out.write(payload)
        return out.toByteArray()
    }

    fun encodeText(text: String): ByteArray = encode(OP_TEXT, text.toByteArray(Charsets.UTF_8))
    fun encodeBinary(payload: ByteArray): ByteArray = encode(OP_BINARY, payload)

    /**
     * Encode one frame with a mask (RFC 6455 §5.1: frames sent by a client
     * MUST be masked; a server — e.g. the nhooyr/websocket relay — rejects
     * unmasked client frames). The relay client ([RelayClient]) sends via
     * this; the direct server path keeps using unmasked [encode].
     * [mask] is supplied by tests for determinism; a random mask is
     * generated when omitted.
     */
    fun encodeMasked(opcode: Int, payload: ByteArray, mask: ByteArray? = null): ByteArray {
        val m = mask ?: ByteArray(4).also { java.security.SecureRandom().nextBytes(it) }
        require(m.size == 4) { "mask must be 4 bytes" }
        val out = ByteArrayOutputStream()
        out.write((0x80) or (opcode and 0x0F))
        val len = payload.size
        when {
            len < 126 -> out.write(0x80 or len)
            len <= 0xFFFF -> { out.write(0x80 or 126); out.write(len shr 8); out.write(len and 0xFF) }
            else -> {
                out.write(0x80 or 127)
                for (i in 7 downTo 0) out.write((len.toLong() shr (8 * i)).toInt() and 0xFF)
            }
        }
        out.write(m)
        for (i in payload.indices) out.write(payload[i].toInt() xor m[i % 4].toInt())
        return out.toByteArray()
    }

    fun encodeMaskedText(text: String): ByteArray = encodeMasked(OP_TEXT, text.toByteArray(Charsets.UTF_8))
    fun encodeMaskedBinary(payload: ByteArray): ByteArray = encodeMasked(OP_BINARY, payload)
    fun encodePing(payload: ByteArray = ByteArray(0)): ByteArray = encode(OP_PING, payload)
    fun encodePong(payload: ByteArray): ByteArray = encode(OP_PONG, payload)
    fun encodeClose(code: Int = 1000, reason: String = ""): ByteArray {
        val r = reason.toByteArray(Charsets.UTF_8)
        val p = ByteArray(2 + r.size)
        p[0] = (code shr 8).toByte(); p[1] = code.toByte()
        r.copyInto(p, 2)
        return encode(OP_CLOSE, p)
    }

    /**
     * Decode one frame from [input]. Returns null only on clean EOF before
     * any byte of a frame. Throws [ProtocolError] on malformed/oversize frames.
     * Handles masked (client) frames, fragmented frames are reassembled by
     * [readMessage] below; this returns raw frames.
     */
    fun decode(input: InputStream): Frame? {
        val b0 = input.read()
        if (b0 == -1) return null
        val b1 = input.read()
        if (b1 == -1) throw ProtocolError("truncated frame header")
        val fin = (b0 and 0x80) != 0
        val opcode = b0 and 0x0F
        if (opcode !in setOf(0, 1, 2, 8, 9, 10)) throw ProtocolError("reserved opcode $opcode")
        if ((b0 and 0x70) != 0) throw ProtocolError("RSV bits set")
        val masked = (b1 and 0x80) != 0
        var len = (b1 and 0x7F).toLong()
        when (len) {
            126L -> { val hi = input.read(); val lo = input.read(); if (hi == -1 || lo == -1) throw ProtocolError("truncated extended length"); len = ((hi shl 8) or lo).toLong() }
            127L -> {
                len = 0
                for (i in 0 until 8) {
                    val b = input.read()
                    if (b == -1) throw ProtocolError("truncated extended length")
                    if (i == 0 && (b and 0x80) != 0) throw ProtocolError("frame length too large")
                    len = (len shl 8) or b.toLong()
                }
            }
        }
        if (opcode in setOf(8, 9, 10) && len > 125) throw ProtocolError("control frame payload too large")
        if (opcode in setOf(8, 9, 10) && !fin) throw ProtocolError("fragmented control frame")
        val max = if (opcode == OP_TEXT || opcode == OP_CONTINUATION) MAX_TEXT_BYTES.toLong() else MAX_BINARY_BYTES.toLong()
        // Continuation frames share the message limit; checked again in readMessage.
        if (opcode != OP_CONTINUATION && len > max) throw ProtocolError("frame exceeds size limit ($len bytes)")
        val mask = if (masked) ByteArray(4).also { readFully(input, it) } else null
        val payload = ByteArray(len.toInt())
        readFully(input, payload)
        if (mask != null) for (i in payload.indices) payload[i] = (payload[i].toInt() xor mask[i % 4].toInt()).toByte()
        return Frame(fin, opcode, payload)
    }

    private fun readFully(input: InputStream, buf: ByteArray) {
        var off = 0
        while (off < buf.size) {
            val n = input.read(buf, off, buf.size - off)
            if (n == -1) throw ProtocolError("truncated frame payload")
            off += n
        }
    }

    /**
     * Read one complete message, reassembling fragments. Returns the opcode
     * of the first fragment (TEXT or BINARY) and the full payload.
     * Ping frames encountered mid-message are returned as [Control.Ping]
     * via [onControl]; close frames throw [CloseReceived].
     */
    sealed class Control { data class Ping(val payload: ByteArray) : Control() }
    class CloseReceived(val code: Int, val reason: String) : Exception("close $code $reason")

    fun readMessage(input: InputStream, onControl: (Control) -> Unit = {}): Frame? {
        var firstOpcode: Int? = null
        val acc = ByteArrayOutputStream()
        while (true) {
            val f = decode(input) ?: return if (firstOpcode == null) null else throw ProtocolError("EOF mid-message")
            when (f.opcode) {
                OP_PING -> onControl(Control.Ping(f.payload))
                OP_PONG -> { /* ignore */ }
                OP_CLOSE -> {
                    val code = if (f.payload.size >= 2) ((f.payload[0].toInt() and 0xFF) shl 8) or (f.payload[1].toInt() and 0xFF) else 1005
                    val reason = if (f.payload.size > 2) String(f.payload, 2, f.payload.size - 2, Charsets.UTF_8) else ""
                    throw CloseReceived(code, reason)
                }
                OP_CONTINUATION -> {
                    if (firstOpcode == null) throw ProtocolError("continuation with no message")
                    acc.write(f.payload)
                    if (acc.size() > MAX_BINARY_BYTES) throw ProtocolError("fragmented message exceeds size limit")
                    if (f.fin) return Frame(true, firstOpcode!!, acc.toByteArray())
                }
                OP_TEXT, OP_BINARY -> {
                    if (firstOpcode != null) throw ProtocolError("new message before previous finished")
                    firstOpcode = f.opcode
                    acc.write(f.payload)
                    if (f.fin) {
                        val limit = if (f.opcode == OP_TEXT) MAX_TEXT_BYTES else MAX_BINARY_BYTES
                        if (acc.size() > limit) throw ProtocolError("message exceeds size limit")
                        return Frame(true, f.opcode, acc.toByteArray())
                    }
                }
                else -> throw ProtocolError("unexpected opcode ${f.opcode}")
            }
        }
    }

    fun write(out: OutputStream, bytes: ByteArray) { out.write(bytes); out.flush() }
    fun writeText(out: OutputStream, text: String) = write(out, encodeText(text))
    fun writeBinary(out: OutputStream, payload: ByteArray) = write(out, encodeBinary(payload))
}

/** Binary media frame header (COMPANION-PROTOCOL.md §1): 1-byte kind + payload. */
object BinaryFrame {
    const val KIND_VIDEO: Byte = 0x01
    const val KIND_AUDIO: Byte = 0x02
    const val KIND_SCREENSHOT: Byte = 0x03
    const val MAX_BYTES = WsFrame.MAX_BINARY_BYTES

    /** Video: u32be pts-ms + u8 flags (bit 0 = keyframe) + Annex B NAL units. */
    fun video(ptsMs: Long, keyframe: Boolean, nal: ByteArray): ByteArray {
        val out = ByteArrayOutputStream()
        out.write(KIND_VIDEO.toInt())
        writeU32(out, ptsMs); out.write(if (keyframe) 1 else 0); out.write(nal)
        return out.toByteArray()
    }

    /** Screenshot: u32be width + u32be height + PNG bytes. */
    fun screenshot(width: Int, height: Int, png: ByteArray): ByteArray {
        val out = ByteArrayOutputStream()
        out.write(KIND_SCREENSHOT.toInt())
        writeU32(out, width.toLong()); writeU32(out, height.toLong()); out.write(png)
        return out.toByteArray()
    }

    private fun writeU32(out: ByteArrayOutputStream, v: Long) {
        for (i in 3 downTo 0) out.write((v shr (8 * i)).toInt() and 0xFF)
    }

    data class Parsed(val kind: Byte, val header: ByteArray, val payload: ByteArray)

    /** Parse a binary frame; unknown kinds are NOT fatal — caller ignores them. */
    fun parse(frame: ByteArray): Parsed {
        require(frame.isNotEmpty()) { "empty binary frame" }
        require(frame.size <= MAX_BYTES) { "binary frame exceeds 4 MiB" }
        val kind = frame[0]
        return when (kind) {
            KIND_VIDEO -> {
                require(frame.size >= 6) { "video frame too short" }
                Parsed(kind, frame.copyOfRange(1, 6), frame.copyOfRange(6, frame.size))
            }
            KIND_AUDIO -> {
                require(frame.size >= 5) { "audio frame too short" }
                Parsed(kind, frame.copyOfRange(1, 5), frame.copyOfRange(5, frame.size))
            }
            KIND_SCREENSHOT -> {
                require(frame.size >= 9) { "screenshot frame too short" }
                Parsed(kind, frame.copyOfRange(1, 9), frame.copyOfRange(9, frame.size))
            }
            else -> Parsed(kind, ByteArray(0), frame.copyOfRange(1, frame.size))
        }
    }

    fun u32be(bytes: ByteArray, off: Int): Long =
        ((bytes[off].toLong() and 0xFF) shl 24) or ((bytes[off + 1].toLong() and 0xFF) shl 16) or
            ((bytes[off + 2].toLong() and 0xFF) shl 8) or (bytes[off + 3].toLong() and 0xFF)
}
