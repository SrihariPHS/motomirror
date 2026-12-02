package com.srihari.motomirror

import android.accessibilityservice.AccessibilityService
import android.app.KeyguardManager
import com.srihari.motomirror.Protocol.Request
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Hand-rolled WebSocket server on ServerSocket (protocol motomirror-companion/1).
 * Zero dependencies: HTTP Upgrade handshake with Sec-WebSocket-Accept,
 * frame encode/decode with masking, ping/pong, close. No Ktor — too heavy
 * for this use (see PLAN §2 note and android/README.md).
 *
 * One client at a time for mirroring (second start_mirror → `busy`);
 * control connections are accepted serially — the Mac holds one session.
 * Idle timeout (protocol §3.5): 120 s of silence stops the encoder but
 * keeps the socket; a further 120 s closes it.
 */
class CompanionServer(
    private val context: Context,
    private val store: PairingStore,
    private val service: MirrorService
) {
    companion object {
        private const val TAG = "CompanionServer"
        const val IDLE_STOP_MS = 120_000L
        const val IDLE_CLOSE_MS = 240_000L
    }

    interface PairingUi {
        /** Current code + issue time, or null when the pairing screen is not showing. */
        fun currentCode(): Pair<String, Long>?
        fun onPaired()
    }

    var pairingUi: PairingUi? = null

    /**
     * Outbound sink for frames that must go back through the relay instead
     * of a direct socket (protocol §2.8). Set by [RelayClient] while its
     * relay connection is up; null otherwise. Replies to relay frames and
     * broadcasts (events, video, screenshots) go through this sink as
     * well as to any direct sockets, so the relay path speaks
     * motomirror-companion/1 exactly as the direct path.
     */
    interface RelaySink {
        fun sendText(text: String)
        fun sendBinary(payload: ByteArray)
    }

    @Volatile var relaySink: RelaySink? = null

    /** Auth state of the single relay session (false until its hello is accepted). Reset on connect. */
    @Volatile private var relayAuthed = false

    /** Called by [RelayClient] when its relay connection is up (after relay_hello). */
    fun onRelayConnected() { relayAuthed = false }

    /**
     * Relay-side entry point: handle one text frame arriving via the relay
     * through the SAME dispatch as a direct socket ([dispatch]), tracking
     * the relay session's auth state the same way [handleClient] tracks a
     * direct socket's. Returns the text reply, or null when no reply is
     * owed (e.g. `bye`, `keyframe`, unknown type). The caller sends the
     * reply back through the relay.
     */
    suspend fun handleRelayText(text: String): String? {
        lastMessageAt = System.currentTimeMillis()
        val reply = dispatch(text, relayAuthed)
        if (isHelloMessage(text)) relayAuthed = store.isPaired() && helloAuthed(text)
        return reply
    }

    /**
     * True when a reply is an auth failure — the session must be dropped
     * (protocol §1: the phone closes the socket on auth failure). The
     * relay client closes its relay connection; re-dialling lets the Mac
     * pair / retry hello over a fresh relay session.
     */
    fun isAuthFailureReply(reply: String?): Boolean {
        if (reply == null) return false
        return try {
            Protocol.parseRequest(reply).obj.str("error") == Protocol.Err.NOT_AUTHORIZED
        } catch (_: Exception) { false }
    }

    /** Called by [RelayClient] when its relay connection drops. Stops any running mirror, as a direct disconnect does. */
    fun onRelayDisconnected() {
        relayAuthed = false
        service.onClientDisconnected()
    }

    private fun isHelloMessage(text: String): Boolean {
        return try { Protocol.parseRequest(text).type == "hello" } catch (_: Exception) { false }
    }

    private var serverSocket: ServerSocket? = null
    private var acceptJob: Job? = null
    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private val running = AtomicBoolean(false)
    private val clients = ConcurrentHashMap.newKeySet<Socket>()

    @Volatile var lastMessageAt: Long = System.currentTimeMillis()
        private set

    fun start(port: Int = Protocol.PORT) {
        if (running.getAndSet(true)) return
        acceptJob = scope.launch {
            try {
                // Bind to all interfaces; the trust model is LAN/tailnet only.
                // Never expose 17431 to the public internet (protocol §0).
                val ss = ServerSocket(port, 50, InetAddress.getByName("0.0.0.0"))
                serverSocket = ss
                Log.i(TAG, "listening on port $port")
                while (running.get()) {
                    val socket = try { ss.accept() } catch (_: IOException) { break }
                    clients.add(socket)
                    scope.launch { handleClient(socket) }
                }
            } catch (e: Exception) {
                Log.e(TAG, "server error", e)
            }
        }
    }

    fun stop() {
        running.set(false)
        try { serverSocket?.close() } catch (_: Exception) {}
        clients.forEach { try { it.close() } catch (_: Exception) {} }
        clients.clear()
        acceptJob?.cancel()
        scope.cancel()
    }

    // ---- per-connection handling ----

    private suspend fun handleClient(socket: Socket) {
        var authed = false
        try {
            socket.soTimeout = 0
            val input = BufferedInputStream(socket.getInputStream())
            val out = BufferedOutputStream(socket.getOutputStream())
            if (!doHandshake(input, out)) { socket.close(); return }
            Log.i(TAG, "websocket connected: ${socket.inetAddress.hostAddress}")
            while (running.get() && !socket.isClosed) {
                val frame = try {
                    WsFrame.readMessage(input) { ctrl ->
                        if (ctrl is WsFrame.Control.Ping) {
                            WsFrame.write(out, WsFrame.encodePong(ctrl.payload))
                        }
                    }
                } catch (e: WsFrame.CloseReceived) {
                    Log.i(TAG, "client closed: ${e.code} ${e.reason}")
                    break
                } catch (e: WsFrame.ProtocolError) {
                    Log.w(TAG, "protocol error, closing: ${e.message}")
                    try { WsFrame.write(out, WsFrame.encodeClose(1002, "protocol error")) } catch (_: Exception) {}
                    break
                }
                if (frame == null) break
                lastMessageAt = System.currentTimeMillis()
                if (frame.isText) {
                    val text = String(frame.payload, Charsets.UTF_8)
                    val reply = dispatch(text, authed)
                    if (reply != null) WsFrame.writeText(out, reply)
                    if (text.contains("\"type\":\"hello\"") || text.contains("\"type\": \"hello\"")) {
                        // Auth state is derived inside dispatch; re-check token validity:
                        authed = store.isPaired() && helloAuthed(text)
                    }
                    if (reply?.contains("\"error\":\"not_authorized\"") == true ||
                        reply?.contains("\"error\": \"not_authorized\"") == true) {
                        // Protocol §1: phone closes the socket on auth failure.
                        break
                    }
                } else if (frame.isBinary) {
                    // The Mac never sends binary frames in v1; ignore.
                    Log.i(TAG, "ignoring client binary frame (${frame.payload.size} bytes)")
                }
                // Idle-timeout safety net (protocol §3.5) is enforced by MirrorService's watchdog.
            }
        } catch (e: Exception) {
            Log.i(TAG, "client disconnected: ${e.message}")
        } finally {
            clients.remove(socket)
            service.onClientDisconnected()
            try { socket.close() } catch (_: Exception) {}
        }
    }

    private fun helloAuthed(helloText: String): Boolean {
        return try {
            val req = Protocol.parseRequest(helloText)
            if (req.type != "hello") return false
            val token = req.obj.str("token")
            token != null && token == store.getToken()
        } catch (_: Exception) { false }
    }

    private fun doHandshake(input: BufferedInputStream, out: BufferedOutputStream): Boolean {
        // Read HTTP headers until the blank line (\r\n\r\n).
        val header = StringBuilder()
        while (header.length < 8192) {
            val b = input.read()
            if (b == -1) return false
            header.append(b.toChar())
            if (header.length >= 4 && header.substring(header.length - 4) == "\r\n\r\n") break
        }
        val text = header.toString()
        val lines = text.split("\r\n")
        val requestLine = lines.firstOrNull() ?: return false
        if (!requestLine.startsWith("GET ") || !requestLine.contains("/mirror")) return false
        val key = lines.firstOrNull { it.startsWith("Sec-WebSocket-Key:", ignoreCase = true) }
            ?.substringAfter(":", "")?.trim() ?: return false
        val accept = WsFrame.acceptKey(key)
        val response = "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: $accept\r\n\r\n"
        out.write(response.toByteArray(Charsets.US_ASCII))
        out.flush()
        return true
    }

    // ---- message dispatch (protocol §2) ----

    /** Returns a text reply, or null when the reply is sent elsewhere (binary screenshot). */
    suspend fun dispatch(text: String, authed: Boolean): String? {
        val req = try { Protocol.parseRequest(text) } catch (e: Exception) {
            Log.w(TAG, "bad JSON: ${e.message}")
            return null // Malformed text frame: Mac closes the socket (protocol §1).
        }
        if (req.type !in Protocol.KNOWN_TYPES) {
            Log.i(TAG, "ignoring unknown message type ${req.type} (protocol §5)")
            return null
        }
        // Auth gate: hello and pair are the only pre-auth messages.
        if (req.type != "hello" && req.type != "pair" && !authed) {
            return Protocol.err(Protocol.resultTypeFor(req.type), req, Protocol.Err.NOT_AUTHORIZED,
                "Send hello with a valid pairing token first.")
        }
        return when (req.type) {
            "hello" -> onHello(req)
            "pair" -> onPair(req)
            "ping" -> Protocol.pong(req, req.obj.long("t") ?: System.currentTimeMillis())
            "bye" -> null // Clean close; the socket shutdown follows from the client.
            "start_mirror" -> onStartMirror(req)
            "stop_mirror" -> { service.stopMirror(); Protocol.ok("stop_mirror_result", req) }
            "keyframe" -> { service.requestKeyframe(); null }
            "input_tap" -> onTap(req)
            "input_swipe" -> onSwipe(req)
            "input_text" -> onText(req)
            "input_key" -> onKey(req)
            "screen" -> onScreen(req)
            "volume" -> onVolume(req)
            "screenshot" -> onScreenshot(req)
            "apps_list" -> onAppsList(req)
            "apps_current" -> onAppsCurrent(req)
            "launch_app" -> onLaunchApp(req)
            "stop_app" -> Protocol.err("stop_app_result", req, Protocol.Err.UNSUPPORTED,
                "Force-stop is not available to a normal app. Use the phone to close the app.")
            "ui_dump" -> onUiDump(req)
            else -> null
        }
    }

    private fun onHello(req: Request): String {
        val token = req.obj.str("token")
        val stored = store.getToken()
        return when {
            token == null || stored == null ->
                Protocol.err("hello_result", req, Protocol.Err.NOT_PAIRED,
                    "This Mac has never been paired with this phone.")
            token != stored ->
                Protocol.err("hello_result", req, Protocol.Err.NOT_AUTHORIZED,
                    "Pairing token rejected.")
            else -> Protocol.helloResult(req, DeviceInfo.build(context, store.deviceId()), isLocked(), store.getFcmToken())
        }
    }

    private fun onPair(req: Request): String {
        val code = req.obj.str("code")
        val current = pairingUi?.currentCode()
        if (current == null) {
            return Protocol.err("pair_result", req, Protocol.Err.NOT_AUTHORIZED,
                "Pairing is not active on the phone. Open MotoMirror and show the pairing code.")
        }
        if (!PairingCode.matches(code, current.first, current.second, System.currentTimeMillis())) {
            return Protocol.err("pair_result", req, Protocol.Err.NOT_AUTHORIZED,
                "Pairing code did not match or has expired.")
        }
        val token = PairingToken.generate()
        store.setToken(token)
        pairingUi?.onPaired()
        // The phone may have started unpaired (relay held off until a
        // token exists, protocol §2.8): a fresh token means the relay can
        // dial now without waiting for a service restart.
        service.onPaired()
        return Protocol.pairResult(req, token, store.getFcmToken())
    }

    private suspend fun onStartMirror(req: Request): String {
        val (quality, err) = Protocol.parseQuality(req)
        if (quality == null) return Protocol.err("start_mirror_result", req, Protocol.Err.BAD_INPUT, err ?: "bad quality")
        if (service.isMirroring) return Protocol.err("start_mirror_result", req, Protocol.Err.BUSY,
            "A mirror session is already running.")
        if (!service.hasCaptureConsent()) {
            return Protocol.err("start_mirror_result", req, Protocol.Err.CAPTURE_DENIED,
                "Screen-capture consent has not been granted on the phone.")
        }
        val size = withContext(Dispatchers.Main) { service.startMirror(quality) }
            ?: return Protocol.err("start_mirror_result", req, Protocol.Err.CAPTURE_DENIED,
                "Could not start screen capture on the phone.")
        return Protocol.ok("start_mirror_result", req, mapOf(
            "width" to Json.num(size.width), "height" to Json.num(size.height)))
    }

    private suspend fun onTap(req: Request): String {
        val err = Protocol.validateTap(req)
        if (err != null) return Protocol.err("input_tap_result", req, Protocol.Err.BAD_INPUT, err)
        val svc = InputService.instance
            ?: return Protocol.err("input_tap_result", req, Protocol.Err.CAPTURE_DENIED,
                "MotoMirror accessibility service is not enabled on the phone.")
        val ok = withContext(Dispatchers.Main) {
            var result = false
            val latch = java.util.concurrent.CountDownLatch(1)
            svc.tap(req.obj.num("x")!!.toFloat(), req.obj.num("y")!!.toFloat()) { r -> result = r; latch.countDown() }
            latch.await(5, java.util.concurrent.TimeUnit.SECONDS)
            result
        }
        return if (ok) Protocol.ok("input_tap_result", req)
        else Protocol.err("input_tap_result", req, Protocol.Err.BAD_INPUT, "Tap was not delivered.")
    }

    private suspend fun onSwipe(req: Request): String {
        val err = Protocol.validateSwipe(req)
        if (err != null) return Protocol.err("input_swipe_result", req, Protocol.Err.BAD_INPUT, err)
        val svc = InputService.instance
            ?: return Protocol.err("input_swipe_result", req, Protocol.Err.CAPTURE_DENIED,
                "MotoMirror accessibility service is not enabled on the phone.")
        val dur = req.obj.num("durationMs")?.toLong() ?: 300L
        val ok = withContext(Dispatchers.Main) {
            var result = false
            val latch = java.util.concurrent.CountDownLatch(1)
            svc.swipe(
                req.obj.num("x1")!!.toFloat(), req.obj.num("y1")!!.toFloat(),
                req.obj.num("x2")!!.toFloat(), req.obj.num("y2")!!.toFloat(), dur
            ) { r -> result = r; latch.countDown() }
            latch.await(5, java.util.concurrent.TimeUnit.SECONDS)
            result
        }
        return if (ok) Protocol.ok("input_swipe_result", req)
        else Protocol.err("input_swipe_result", req, Protocol.Err.BAD_INPUT, "Swipe was not delivered.")
    }

    private suspend fun onText(req: Request): String {
        val err = Protocol.validateInputText(req)
        if (err != null) return Protocol.err("input_text_result", req, Protocol.Err.BAD_INPUT, err)
        val svc = InputService.instance
            ?: return Protocol.err("input_text_result", req, Protocol.Err.CAPTURE_DENIED,
                "MotoMirror accessibility service is not enabled on the phone.")
        val ok = withContext(Dispatchers.Main) { svc.setText(req.obj.str("text")!!) }
        return if (ok) Protocol.ok("input_text_result", req)
        else Protocol.err("input_text_result", req, Protocol.Err.BAD_INPUT, "No editable field is focused.")
    }

    private suspend fun onKey(req: Request): String {
        val err = Protocol.validateKey(req)
        if (err != null) return Protocol.err("input_key_result", req, Protocol.Err.UNSUPPORTED,
            "Companion mode supports BACK, HOME, RECENTS, POWER, VOLUME_UP and VOLUME_DOWN only. Arbitrary keycodes need adb.")
        val key = req.obj.str("key")!!
        if (key == "VOLUME_UP" || key == "VOLUME_DOWN") {
            val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            am.adjustStreamVolume(AudioManager.STREAM_MUSIC,
                if (key == "VOLUME_UP") AudioManager.ADJUST_RAISE else AudioManager.ADJUST_LOWER, 0)
            return Protocol.ok("input_key_result", req)
        }
        val svc = InputService.instance
            ?: return Protocol.err("input_key_result", req, Protocol.Err.CAPTURE_DENIED,
                "MotoMirror accessibility service is not enabled on the phone.")
        val ok = withContext(Dispatchers.Main) { svc.performKey(key) }
        return if (ok) Protocol.ok("input_key_result", req)
        else Protocol.err("input_key_result", req, Protocol.Err.BAD_INPUT, "Key action was not delivered.")
    }

    private suspend fun onScreen(req: Request): String {
        val action = req.obj.str("action")
            ?: return Protocol.err("screen_result", req, Protocol.Err.BAD_INPUT, "missing action")
        return when (action) {
            "wake" -> {
                withContext(Dispatchers.Main) { service.wakeAndDismissKeyguard() }
                Protocol.ok("screen_result", req, mapOf("locked" to Json.bool(isLocked())))
            }
            "sleep" -> {
                val svc = InputService.instance
                val ok = svc?.performGlobalAction(AccessibilityService.GLOBAL_ACTION_LOCK_SCREEN) ?: false
                if (ok) Protocol.ok("screen_result", req, mapOf("locked" to Json.bool(true)))
                else Protocol.err("screen_result", req, Protocol.Err.CAPTURE_DENIED,
                    "MotoMirror accessibility service is not enabled on the phone.")
            }
            else -> Protocol.err("screen_result", req, Protocol.Err.BAD_INPUT, "action must be wake or sleep")
        }.let { reply ->
            // Rotation: not writable by a normal app unless WRITE_SETTINGS is held.
            val rotation = req.obj.num("rotation")
            if (rotation != null) {
                if (Settings.System.canWrite(context)) {
                    // Best effort: lock rotation to the requested orientation.
                    // (User-granted WRITE_SETTINGS only; otherwise unsupported.)
                    withContext(Dispatchers.Main) {
                        try {
                            Settings.System.putInt(context.contentResolver,
                                Settings.System.USER_ROTATION, rotation.toInt())
                            Settings.System.putInt(context.contentResolver,
                                Settings.System.ACCELEROMETER_ROTATION, 0)
                        } catch (_: Exception) {}
                    }
                    reply
                } else {
                    Protocol.err("screen_result", req, Protocol.Err.UNSUPPORTED,
                        "Rotation needs the WRITE_SETTINGS grant (Settings → MotoMirror → Modify system settings).")
                }
            } else reply
        }
    }

    private fun onVolume(req: Request): String {
        val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val action = req.obj.str("action")
            ?: return Protocol.err("volume_result", req, Protocol.Err.BAD_INPUT, "missing action")
        return when (action) {
            "get" -> Protocol.ok("volume_result", req, mapOf(
                "level" to Json.num(am.getStreamVolume(AudioManager.STREAM_MUSIC)),
                "max" to Json.num(am.getStreamMaxVolume(AudioManager.STREAM_MUSIC))))
            "set" -> {
                val level = req.obj.int("level")
                    ?: return Protocol.err("volume_result", req, Protocol.Err.BAD_INPUT, "missing level")
                val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                if (level !in 0..max) return Protocol.err("volume_result", req, Protocol.Err.BAD_INPUT, "level out of range")
                am.setStreamVolume(AudioManager.STREAM_MUSIC, level, 0)
                Protocol.ok("volume_result", req, mapOf("level" to Json.num(level), "max" to Json.num(max)))
            }
            else -> Protocol.err("volume_result", req, Protocol.Err.BAD_INPUT, "action must be get or set")
        }
    }

    private suspend fun onScreenshot(req: Request): String {
        // While mirroring the Mac uses its last decoded frame (protocol §4).
        // Here: one-shot via the held MediaProjection session, else capture_denied.
        if (!service.hasCaptureConsent()) {
            return Protocol.err("screenshot_result", req, Protocol.Err.CAPTURE_DENIED,
                "Screen-capture consent has not been granted on the phone.")
        }
        val shot = withContext(Dispatchers.IO) { service.takeScreenshot() }
            ?: return Protocol.err("screenshot_result", req, Protocol.Err.CAPTURE_DENIED,
                "One-shot screenshot failed.")
        service.sendBinary(BinaryFrame.screenshot(shot.width, shot.height, shot.png))
        return Protocol.ok("screenshot_result", req, mapOf(
            "width" to Json.num(shot.width), "height" to Json.num(shot.height)))
    }

    private fun onAppsList(req: Request): String {
        val includeSystem = req.obj.bool("includeSystem") ?: false
        val pm = context.packageManager
        val apps = pm.getInstalledPackages(0).filter { pkg ->
            includeSystem || (pkg.applicationInfo?.flags?.and(android.content.pm.ApplicationInfo.FLAG_SYSTEM) ?: 0) == 0
        }.map { Json.obj("package" to Json.str(it.packageName)) }
        return Protocol.ok("apps_list_result", req, mapOf("apps" to Json.arr(apps)))
    }

    private fun onAppsCurrent(req: Request): String {
        var pkg = InputService.lastForegroundPackage
        var activity = InputService.lastForegroundActivity
        if (pkg == null) {
            // Fallback: UsageStatsManager (needs PACKAGE_USAGE_STATS grant).
            try {
                val usm = context.getSystemService(Context.USAGE_STATS_SERVICE) as UsageStatsManager
                val now = System.currentTimeMillis()
                val stats = usm.queryUsageStats(UsageStatsManager.INTERVAL_DAILY, now - 60_000, now)
                val latest = stats?.maxByOrNull { it.lastTimeUsed }
                pkg = latest?.packageName
            } catch (_: Exception) {}
        }
        val extra = LinkedHashMap<String, JsonValue>()
        pkg?.let { extra["package"] = Json.str(it) }
        activity?.let { extra["activity"] = Json.str(it) }
        return Protocol.ok("apps_current_result", req, extra)
    }

    private fun onLaunchApp(req: Request): String {
        val pkg = req.obj.str("package")
            ?: return Protocol.err("launch_app_result", req, Protocol.Err.BAD_INPUT, "missing package")
        val intent = context.packageManager.getLaunchIntentForPackage(pkg)
            ?: return Protocol.err("launch_app_result", req, Protocol.Err.BAD_INPUT, "No launcher activity for $pkg")
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            context.startActivity(intent)
            val component = intent.component?.flattenToString() ?: pkg
            Protocol.ok("launch_app_result", req, mapOf("component" to Json.str(component)))
        } catch (e: Exception) {
            Protocol.err("launch_app_result", req, Protocol.Err.BAD_INPUT, "Could not launch $pkg: ${e.message}")
        }
    }

    private fun onUiDump(req: Request): String {
        val svc = InputService.instance
            ?: return Protocol.err("ui_dump_result", req, Protocol.Err.CAPTURE_DENIED,
                "MotoMirror accessibility service is not enabled on the phone.")
        val elements = svc.uiDump()
        return Protocol.ok("ui_dump_result", req, mapOf("elements" to elements))
    }

    fun isLocked(): Boolean {
        val km = context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        return km.isKeyguardLocked
    }

    /** Send a text event to all connected clients (best effort), direct and relay. */
    fun broadcastEvent(text: String) {
        for (socket in clients) {
            try {
                synchronized(socket) {
                    WsFrame.writeText(BufferedOutputStream(socket.getOutputStream()), text)
                }
            } catch (_: Exception) {}
        }
        try { relaySink?.sendText(text) } catch (_: Exception) {}
    }

    /** Send a binary frame to all connected clients (video / screenshot), direct and relay. */
    fun broadcastBinary(payload: ByteArray) {
        for (socket in clients) {
            try {
                synchronized(socket) {
                    WsFrame.writeBinary(BufferedOutputStream(socket.getOutputStream()), payload)
                }
            } catch (_: Exception) {}
        }
        try { relaySink?.sendBinary(payload) } catch (_: Exception) {}
    }

    fun sendBinaryToAll(payload: ByteArray) = broadcastBinary(payload)
}
