package com.srihari.motomirror

import com.srihari.motomirror.JsonValue.Arr
import com.srihari.motomirror.JsonValue.Bool
import com.srihari.motomirror.JsonValue.Null
import com.srihari.motomirror.JsonValue.Num
import com.srihari.motomirror.JsonValue.Obj
import com.srihari.motomirror.JsonValue.Str

/**
 * motomirror-companion/1 control messages (COMPANION-PROTOCOL.md §2).
 * Pure encode/decode + validation; no Android dependencies so the whole
 * message table is unit-testable (ProtocolTest). The server (CompanionServer)
 * only adds transport + device state on top of this.
 *
 * No message types or fields beyond the frozen protocol are invented here.
 */
object Protocol {
    const val CLIENT_ID = "motomirror-mac/1.0"
    const val PORT = 17431
    const val NSD_SERVICE_TYPE = "_motomirror._tcp"
    const val MAX_TEXT_CHARS = 2000

    /** Error codes, protocol §2. */
    object Err {
        const val NOT_PAIRED = "not_paired"
        const val NOT_AUTHORIZED = "not_authorized"
        const val CAPTURE_DENIED = "capture_denied"
        const val BAD_INPUT = "bad_input"
        const val UNSUPPORTED = "unsupported"
        const val BUSY = "busy"
    }

    val SUPPORTED_KEYS = setOf("BACK", "HOME", "RECENTS", "POWER", "VOLUME_UP", "VOLUME_DOWN")
    val VALID_MAX_SIZES = setOf(720, 1080, 1440, 1920)

    data class Request(val type: String, val id: JsonValue?, val obj: Obj) {
        /** id echoed verbatim in replies (string or number, or absent). */
        fun idJson(): JsonValue? = id
    }

    /** Parse one text frame. Throws IllegalArgumentException on bad JSON / missing type. */
    fun parseRequest(text: String): Request {
        require(text.toByteArray(Charsets.UTF_8).size <= WsFrame.MAX_TEXT_BYTES) { "text frame exceeds 64 KiB" }
        val v = Json.parse(text)
        require(v is Obj) { "message is not a JSON object" }
        val type = v.str("type") ?: throw IllegalArgumentException("message has no type")
        return Request(type, v.get("id"), v)
    }

    // ---- reply builders (every reply echoes `id` when present) ----

    private fun base(resultType: String, req: Request?, ok: Boolean): LinkedHashMap<String, JsonValue> {
        val m = LinkedHashMap<String, JsonValue>()
        m["type"] = Str(resultType)
        req?.idJson()?.let { if (it !is Null) m["id"] = it }
        m["ok"] = Bool(ok)
        return m
    }

    fun ok(resultType: String, req: Request?, extra: Map<String, JsonValue> = emptyMap()): String {
        val m = base(resultType, req, true); m.putAll(extra)
        return Json.stringify(Obj(m))
    }

    fun err(resultType: String, req: Request?, code: String, message: String): String {
        val m = base(resultType, req, false)
        m["error"] = Str(code); m["message"] = Str(message)
        return Json.stringify(Obj(m))
    }

    /**
     * Successful hello_result (protocol §2.1). [fcmToken] is included as
     * `fcm_token` only when non-null and non-empty — i.e. only when FCM is
     * configured and a token has been issued. Absent otherwise; absence is
     * never an error.
     */
    fun helloResult(req: Request?, device: Obj, locked: Boolean, fcmToken: String? = null): String {
        val extra = LinkedHashMap<String, JsonValue>()
        extra["device"] = device
        extra["locked"] = Bool(locked)
        if (!fcmToken.isNullOrEmpty()) extra["fcm_token"] = Str(fcmToken)
        return ok("hello_result", req, extra)
    }

    /**
     * Successful pair_result (protocol §2.1). [fcmToken] is included as
     * `fcm_token` only when non-null and non-empty, same rule as helloResult.
     */
    fun pairResult(req: Request?, token: String, fcmToken: String? = null): String {
        val extra = LinkedHashMap<String, JsonValue>()
        extra["token"] = Str(token)
        if (!fcmToken.isNullOrEmpty()) extra["fcm_token"] = Str(fcmToken)
        return ok("pair_result", req, extra)
    }

    fun pong(req: Request?, t: Long): String {
        val m = LinkedHashMap<String, JsonValue>()
        m["type"] = Str("pong")
        req?.idJson()?.let { if (it !is Null) m["id"] = it }
        m["t"] = Num(t.toDouble())
        return Json.stringify(Obj(m))
    }

    fun event(name: String, extra: Map<String, JsonValue> = emptyMap()): String {
        val m = LinkedHashMap<String, JsonValue>()
        m["type"] = Str("event"); m["name"] = Str(name); m.putAll(extra)
        return Json.stringify(Obj(m))
    }

    // ---- request field validation (pure, unit-tested) ----

    data class Quality(val maxSize: Int, val bitrateMbps: Double, val maxFps: Int, val audio: Boolean, val screenOff: Boolean, val stayAwake: Boolean)

    /** Returns Quality or null + error string if invalid. */
    fun parseQuality(req: Request): Pair<Quality?, String?> {
        val q = req.obj.obj("quality") ?: return null to "missing quality"
        val maxSize = q.int("maxSize") ?: return null to "missing quality.maxSize"
        if (maxSize !in VALID_MAX_SIZES) return null to "maxSize must be one of 720, 1080, 1440, 1920"
        val bitrate = q.num("bitrateMbps") ?: return null to "missing quality.bitrateMbps"
        if (bitrate <= 0 || bitrate > 50) return null to "bitrateMbps out of range"
        val fps = q.int("maxFps") ?: return null to "missing quality.maxFps"
        if (fps !in 1..120) return null to "maxFps out of range"
        return Quality(maxSize, bitrate, fps, q.bool("audio") ?: false, q.bool("screenOff") ?: false, q.bool("stayAwake") ?: false) to null
    }

    fun validateInputText(req: Request): String? {
        val text = req.obj.str("text") ?: return "missing text"
        if (text.length > MAX_TEXT_CHARS) return "text exceeds 2000 characters"
        if (text.contains('\n') || text.contains('\r')) return "text must not contain newlines"
        return null
    }

    fun validateTap(req: Request): String? {
        if (req.obj.num("x") == null || req.obj.num("y") == null) return "missing x/y"
        return null
    }

    fun validateSwipe(req: Request): String? {
        for (k in listOf("x1", "y1", "x2", "y2")) if (req.obj.num(k) == null) return "missing $k"
        val d = req.obj.num("durationMs")
        if (d != null && (d < 0 || d > 10_000)) return "durationMs out of range"
        return null
    }

    /** Key validation: mapped keys only; anything else → unsupported (protocol §2.3). */
    fun validateKey(req: Request): String? {
        val key = req.obj.str("key") ?: return "missing key"
        if (key !in SUPPORTED_KEYS) return "unsupported key: $key"
        return null
    }

    fun resultTypeFor(requestType: String): String = when (requestType) {
        "bye" -> ""
        else -> "${requestType}_result"
    }

    /** Message types the server dispatches (protocol §2). Unknown types are ignored per §5. */
    val KNOWN_TYPES = setOf(
        "hello", "pair", "ping", "bye", "start_mirror", "stop_mirror", "keyframe",
        "input_tap", "input_swipe", "input_text", "input_key", "screen", "volume",
        "screenshot", "apps_list", "apps_current", "launch_app", "stop_app", "ui_dump"
    )
}
