package com.srihari.motomirror.companion

import android.app.KeyguardManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.media.AudioManager
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.util.Base64
import android.view.KeyEvent
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/**
 * Executes one JSON command from the relay and returns one JSON result.
 * Commands are serialized by the relay connection, so simple mutable state
 * (the last snapshot) is safe.
 */
class CommandDispatcher(private val context: Context) {
    private var lastNodes: List<JSONObject> = emptyList()
    private var wakeLock: PowerManager.WakeLock? = null

    // One worker keeps commands serialized; the deadline keeps a hung native
    // call from wedging the relay (the worker finishes it in the background).
    private val worker = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "motomirror-command").apply { isDaemon = true }
    }

    fun handle(request: JSONObject): JSONObject {
        val id = request.optString("id")
        val command = request.optString("cmd")
        val arguments = request.optJSONObject("args") ?: JSONObject()
        val response = JSONObject().put("id", id).put("type", "result")
        val future = worker.submit<Any> { execute(command, arguments) }
        return try {
            val result = future.get(timeoutMillis(command), TimeUnit.MILLISECONDS)
            response.put("ok", true).put("result", result)
        } catch (_: TimeoutException) {
            response.put("ok", false).put("error", "timed out (native call still running)")
        } catch (error: ExecutionException) {
            val cause = error.cause
            response.put(
                "ok", false
            ).put("error", cause?.message ?: cause?.javaClass?.simpleName ?: "failed")
        } catch (error: Exception) {
            response.put("ok", false)
                .put("error", error.message ?: error.javaClass.simpleName)
        }
    }

    private fun timeoutMillis(command: String): Long = when (command) {
        "wait" -> 60_000
        "snapshot", "screenshot" -> 20_000
        "swipe", "longPress", "pinch", "tap", "click", "type", "paste", "focus" -> 15_000
        else -> 10_000
    }

    private fun execute(command: String, args: JSONObject): Any {
        val service = PhoneAccessibilityService.instance
        return when (command) {
            "status", "deviceInfo", "info" -> deviceInfo()
            "snapshot" -> {
                val maximum = args.optInt("maxNodes", 400)
                val svc = requireService(service)
                var snapshot = svc.snapshot(maximum)
                // A window transition can expose no root for a moment; retry once or twice.
                var attempts = 0
                while ((snapshot.optBoolean("rootAvailable") == false ||
                        (snapshot.optJSONArray("nodes")?.length() ?: 0) == 0) && attempts < 2
                ) {
                    Thread.sleep(300)
                    snapshot = svc.snapshot(maximum)
                    attempts++
                }
                val raw = snapshot.optJSONArray("nodes") ?: JSONArray()
                val parsed = (0 until raw.length()).map { raw.getJSONObject(it) }
                val nodes = if (args.optBoolean("raw", false)) parsed.take(maximum) else distill(parsed, maximum)
                lastNodes = nodes
                val numbered = JSONArray()
                nodes.forEachIndexed { index, node ->
                    numbered.put(JSONObject(node.toString()).put("index", index))
                }
                snapshot.put("nodes", numbered).put("elementCount", nodes.size)
            }
            "wait" -> {
                val svc = requireService(service)
                val deadline = System.currentTimeMillis() + args.optLong("timeout", 15) * 1000
                val text = args.optText("text")
                val id = args.optText("id")
                val desc = args.optText("desc")
                if (text == null && id == null && desc == null) {
                    throw IllegalArgumentException("Give text, id, or desc to wait for")
                }
                while (System.currentTimeMillis() < deadline) {
                    val candidates = svc.snapshot().optJSONArray("nodes") ?: JSONArray()
                    for (position in 0 until candidates.length()) {
                        val node = candidates.getJSONObject(position)
                        val matched =
                            (text == null || node.optString("text").contains(text, true) ||
                                node.optString("desc").contains(text, true)) &&
                            (id == null || node.optString("id").contains(id, true)) &&
                            (desc == null || node.optString("desc").contains(desc, true))
                        if (matched) {
                            return JSONObject()
                                .put("found", true)
                                .put("text", node.optString("text"))
                                .put("desc", node.optString("desc"))
                                .put("x", node.optInt("x") + node.optInt("w") / 2)
                                .put("y", node.optInt("y") + node.optInt("h") / 2)
                        }
                    }
                    Thread.sleep(400)
                }
                throw IllegalStateException("Timed out waiting for the element")
            }
            "tap" -> {
                val svc = requireService(service)
                val target = resolveTarget(svc, args)
                if (!target.tap(svc)) throw IllegalStateException("Tap gesture was rejected.")
                JSONObject().put("tapped", target.description)
            }
            "longPress", "longpress", "long_press" -> {
                val svc = requireService(service)
                val target = resolveTarget(svc, args)
                val duration = args.optLong("duration", 800).coerceIn(300, 10_000)
                if (!target.longPress(svc, duration)) {
                    throw IllegalStateException("Long-press gesture was rejected.")
                }
                JSONObject().put("longPressed", target.description)
            }
            "click" -> {
                val clicked = requireService(service).click(
                    args.optText("text"), args.optText("id"), args.optText("desc")
                )
                if (!clicked) throw IllegalStateException("No matching clickable element.")
                JSONObject().put("clicked", true)
            }
            "focus" -> {
                val focused = requireService(service).focus(
                    args.optText("text"), args.optText("id"), args.optText("desc")
                )
                if (!focused) throw IllegalStateException("No matching element to focus.")
                JSONObject().put("focused", true)
            }
            "type", "setText", "text" -> {
                val text = args.optString("text")
                if (text.isEmpty()) throw IllegalArgumentException("text is required")
                val svc = requireService(service)
                val typed = svc.setText(text, args.optText("targetText"), args.optText("targetId"))
                if (!typed) {
                    // Fall back to clipboard + ACTION_PASTE, which also handles
                    // editors that refuse ACTION_SET_TEXT.
                    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    clipboard.setPrimaryClip(ClipData.newPlainText("MotoMirror", text))
                    if (!svc.paste()) throw IllegalStateException("No focused editable field.")
                }
                JSONObject().put("typed", text.length)
            }
            "paste" -> {
                val text = args.optString("text")
                if (text.isEmpty()) throw IllegalArgumentException("text is required")
                val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                clipboard.setPrimaryClip(ClipData.newPlainText("MotoMirror", text))
                if (!requireService(service).paste()) {
                    throw IllegalStateException("No focused editable field.")
                }
                JSONObject().put("pasted", text.length)
            }
            "volume" -> {
                val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                val maximum = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                if (args.optString("action", "get") == "set") {
                    val level = args.optInt("level", maximum / 2).coerceIn(0, maximum)
                    audio.setStreamVolume(AudioManager.STREAM_MUSIC, level, 0)
                }
                JSONObject()
                    .put("level", audio.getStreamVolume(AudioManager.STREAM_MUSIC))
                    .put("max", maximum)
            }
            "media" -> {
                val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                val action = args.optString("action", "playPause")
                val keyCode = when (action) {
                    "play" -> KeyEvent.KEYCODE_MEDIA_PLAY
                    "pause" -> KeyEvent.KEYCODE_MEDIA_PAUSE
                    "playPause", "toggle" -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
                    "next" -> KeyEvent.KEYCODE_MEDIA_NEXT
                    "previous", "prev" -> KeyEvent.KEYCODE_MEDIA_PREVIOUS
                    "stop" -> KeyEvent.KEYCODE_MEDIA_STOP
                    else -> throw IllegalArgumentException(
                        "media action must be play, pause, playPause, next, previous, or stop"
                    )
                }
                audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, keyCode))
                audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, keyCode))
                JSONObject().put("media", action)
            }
            "swipe" -> {
                val done = requireService(service).swipe(
                    args.optDouble("x1").toFloat(), args.optDouble("y1").toFloat(),
                    args.optDouble("x2").toFloat(), args.optDouble("y2").toFloat(),
                    args.optLong("duration", 300)
                )
                if (!done) throw IllegalStateException("Swipe gesture was rejected.")
                JSONObject().put("swiped", true)
            }
            "pinch" -> {
                val scale = args.optDouble("scale", 2.0).toFloat()
                val done = requireService(service).pinch(
                    args.optDouble("x", 540.0).toFloat(),
                    args.optDouble("y", 1200.0).toFloat(),
                    scale, args.optLong("duration", 400)
                )
                if (!done) throw IllegalStateException("Pinch gesture was rejected.")
                JSONObject().put("pinched", scale)
            }
            "scroll" -> {
                val direction = args.optString("direction", "down")
                val forward = args.optBoolean("forward", direction == "down" || direction == "right")
                val scrolled = requireService(service).scroll(direction, forward)
                if (!scrolled) throw IllegalStateException("No scrollable element.")
                JSONObject().put("scrolled", direction)
            }
            "key", "global" -> {
                val action = args.optString("action", args.optString("name"))
                if (action.isEmpty()) throw IllegalArgumentException("action is required")
                val done = requireService(service).globalAction(action)
                if (!done) throw IllegalStateException("Unsupported or failed global action: $action")
                JSONObject().put("action", action)
            }
            "screenshot" -> screenshot(args)
            "notifications" -> JSONObject()
                .put("notifications", PhoneNotificationListener.active())
            "clipboard" -> clipboard(args)
            "apps" -> apps(args)
            "current" -> JSONObject().put(
                "package", PhoneAccessibilityService.instance?.lastPackage ?: JSONObject.NULL
            )
            "launch" -> launch(args.optString("package"))
            "openUrl", "open" -> openUrl(args.optString("url"))
            "unlock" -> {
                if (!SettingsStore(context).allowUnlock) {
                    throw IllegalStateException(
                        "Unlocking is disabled in the companion app. The user can allow it there."
                    )
                }
                val keyguard = context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
                val locked = keyguard.isKeyguardLocked
                if (locked) {
                    context.startActivity(
                        Intent(context, UnlockActivity::class.java)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    )
                }
                JSONObject()
                    .put("wasLocked", locked)
                    .put("secure", keyguard.isDeviceSecure)
                    .put(
                        "consent",
                        if (keyguard.isDeviceSecure) {
                            "The user must dismiss the lock themselves; the agent never sees the credential."
                        } else {
                            "Dismissed the non-secure keyguard."
                        }
                    )
            }
            "keepAwake", "awake" -> {
                val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
                val seconds = args.optLong("seconds", 600).coerceIn(30, 3600)
                wakeLock?.let { if (it.isHeld) it.release() }
                wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "motomirror:agent")
                    .apply { acquire(seconds * 1000) }
                JSONObject().put("held", true).put("seconds", seconds)
            }
            "releaseAwake" -> {
                wakeLock?.let { if (it.isHeld) it.release() }
                wakeLock = null
                JSONObject().put("held", false)
            }
            "ping" -> JSONObject().put("pong", System.currentTimeMillis())
            else -> throw IllegalArgumentException("Unknown command: $command")
        }
    }

    // MARK: - Targets

    private inner class Target(
        val x: Float,
        val y: Float,
        val description: String
    ) {
        fun tap(service: PhoneAccessibilityService): Boolean = service.tap(x, y)
        fun longPress(service: PhoneAccessibilityService, duration: Long): Boolean =
            service.longPress(x, y, duration)
    }

    private fun resolveTarget(service: PhoneAccessibilityService, args: JSONObject): Target {
        if (args.has("x") && args.has("y")) {
            return Target(
                args.optDouble("x").toFloat(),
                args.optDouble("y").toFloat(),
                "${args.optDouble("x")},${args.optDouble("y")}"
            )
        }
        if (args.has("index")) {
            val index = args.optInt("index")
            val node = lastNodes.firstOrNull { it.optInt("index") == index }
                ?: throw IllegalArgumentException("No element #$index; take a snapshot first.")
            return Target(
                node.optDouble("x").toFloat() + node.optInt("w") / 2f,
                node.optDouble("y").toFloat() + node.optInt("h") / 2f,
                "#$index ${node.optString("text").ifEmpty { node.optString("desc") }}"
            )
        }
        val snapshotNodes = currentNodeSnapshot()
        val text = args.optText("text")
        val id = args.optText("id")
        val desc = args.optText("desc")
        val node = snapshotNodes.firstOrNull { candidate ->
            (text == null || candidate.optString("text").contains(text, true) ||
                candidate.optString("desc").contains(text, true)) &&
                (id == null || candidate.optString("id").contains(id, true)) &&
                (desc == null || candidate.optString("desc").contains(desc, true))
        } ?: throw IllegalArgumentException("No UI element matched.")
        return Target(
            node.optDouble("x").toFloat() + node.optInt("w") / 2f,
            node.optDouble("y").toFloat() + node.optInt("h") / 2f,
            node.optString("text").ifEmpty { node.optString("desc") }
        )
    }

    /** Keeps labelled or actionable nodes, removes duplicates, orders top-to-bottom. */
    private fun distill(nodes: List<JSONObject>, maximum: Int): List<JSONObject> {
        val seen = HashSet<String>()
        val items = ArrayList<JSONObject>()
        for (node in nodes) {
            val width = node.optInt("w")
            val height = node.optInt("h")
            if (width <= 0 || height <= 0) continue
            val label = node.optString("text")
                .ifEmpty { node.optString("desc") }
                .ifEmpty { node.optString("hint") }
            if (label.isEmpty() && !node.optBoolean("clickable") && !node.optBoolean("editable")) continue
            val key = "$label|${node.optInt("x")},${node.optInt("y")},$width,$height"
            if (!seen.add(key)) continue
            items.add(node)
        }
        items.sortWith(compareBy({ it.optInt("y") }, { it.optInt("x") }))
        return items.take(maximum)
    }

    private fun currentNodeSnapshot(): List<JSONObject> {
        val service = PhoneAccessibilityService.instance ?: return emptyList()
        val nodes = service.snapshot().optJSONArray("nodes") ?: return emptyList()
        return (0 until nodes.length()).map { nodes.getJSONObject(it) }
    }

    // MARK: - Device features

    private fun deviceInfo(): JSONObject {
        val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        val battery = context.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        val version = try {
            context.packageManager.getPackageInfo(context.packageName, 0).versionName
        } catch (_: Exception) {
            "unknown"
        }
        return JSONObject()
            .put("model", Build.MODEL)
            .put("manufacturer", Build.MANUFACTURER)
            .put("android", Build.VERSION.RELEASE)
            .put("sdk", Build.VERSION.SDK_INT)
            .put("version", version ?: "unknown")
            .put("accessibility", PhoneAccessibilityService.isRunning())
            .put("notificationListener", PhoneNotificationListener.instance != null)
            .put("screenOn", power.isInteractive)
            .put("battery", battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY))
            .put("charging", battery.isCharging)
            .put(
                "currentApp",
                PhoneAccessibilityService.instance?.lastPackage ?: JSONObject.NULL
            )
    }

    private fun screenshot(args: JSONObject): JSONObject {
        val service = requireService(PhoneAccessibilityService.instance)
        var capture = service.screenshot()
        if (capture.bitmap == null && capture.errorCode == PhoneAccessibilityService.ERROR_RATE_LIMIT) {
            // Android allows about one accessibility screenshot per second.
            Thread.sleep(1_200)
            capture = service.screenshot()
        }
        val captured = capture.bitmap ?: throw IllegalStateException(
            when (capture.errorCode) {
                PhoneAccessibilityService.ERROR_RATE_LIMIT -> "Screenshot rate limit; try again in a second."
                PhoneAccessibilityService.ERROR_SECURE_WINDOW -> "The screen is secure and cannot be captured."
                null -> "Screenshot needs Android 11 or newer."
                else -> "Screenshot failed (code ${capture.errorCode})."
            }
        )
        // Full-resolution PNGs take seconds to compress and ship; an agent
        // rarely needs more than a readable 1600 px edge.
        val maxDimension = args.optInt("max", 1600).coerceIn(320, 4000)
        val format = args.optString("format", "jpg").lowercase()
        val scale = minOf(1f, maxDimension.toFloat() / maxOf(captured.width, captured.height))
        val bitmap = if (scale < 1f) {
            Bitmap.createScaledBitmap(
                captured,
                (captured.width * scale).toInt().coerceAtLeast(1),
                (captured.height * scale).toInt().coerceAtLeast(1),
                true
            ).also { captured.recycle() }
        } else {
            captured
        }
        val stream = ByteArrayOutputStream()
        val encoding = if (format == "png") Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG
        bitmap.compress(encoding, if (format == "png") 100 else 85, stream)
        val bytes = stream.toByteArray()
        val payload = JSONObject()
            .put("width", bitmap.width)
            .put("height", bitmap.height)
            .put("format", if (format == "png") "png" else "jpg")
            .put("base64", Base64.encodeToString(bytes, Base64.NO_WRAP))
        bitmap.recycle()
        return payload
    }

    private fun clipboard(args: JSONObject): JSONObject {
        val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        return when (args.optString("action", "get")) {
            "set" -> {
                manager.setPrimaryClip(ClipData.newPlainText("MotoMirror", args.optString("text")))
                JSONObject().put("set", true)
            }
            else -> {
                val clip = manager.primaryClip
                val text = if (clip != null && clip.itemCount > 0) {
                    clip.getItemAt(0).coerceToText(context).toString()
                } else {
                    ""
                }
                JSONObject().put("text", text)
            }
        }
    }

    private fun apps(args: JSONObject): JSONObject {
        return when (args.optString("action", "current")) {
            "launch" -> launch(args.optString("package"))
            "current" -> JSONObject()
                .put("package", PhoneAccessibilityService.instance?.lastPackage ?: JSONObject.NULL)
            "list" -> {
                val packages = context.packageManager.getInstalledPackages(0)
                    .map { it.packageName }
                    .sorted()
                JSONObject().put("packages", JSONArray(packages))
            }
            else -> throw IllegalArgumentException("apps action must be list, current, or launch")
        }
    }

    private fun launch(packageName: String): JSONObject {
        if (packageName.isEmpty()) throw IllegalArgumentException("package is required")
        val intent = context.packageManager.getLaunchIntentForPackage(packageName)
            ?: throw IllegalArgumentException("No launcher activity for $packageName")
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        return JSONObject().put("launched", packageName)
    }

    private fun openUrl(url: String): JSONObject {
        if (url.isEmpty()) throw IllegalArgumentException("url is required")
        val intent = Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        return JSONObject().put("opened", url)
    }

    private fun requireService(service: PhoneAccessibilityService?): PhoneAccessibilityService =
        service ?: throw IllegalStateException(
            "Accessibility service is off. Enable MotoMirror phone control in Settings > Accessibility."
        )
}

private fun JSONObject.optText(key: String): String? =
    if (has(key) && !isNull(key)) optString(key).takeIf { it.isNotEmpty() } else null
