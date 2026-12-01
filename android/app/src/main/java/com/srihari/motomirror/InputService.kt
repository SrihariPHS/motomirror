package com.srihari.motomirror

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Path
import android.graphics.Rect
import android.os.Bundle
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * Input injection (PLAN §2.4): AccessibilityService.
 * Tap/swipe via dispatchGesture, text via ACTION_SET_TEXT with
 * clipboard + ACTION_PASTE fallback, keys via performGlobalAction
 * (mapped keys only — arbitrary KEYCODE_* is not injectable by a normal
 * app and returns `unsupported` at the protocol layer).
 * Also: UI tree walk for ui_dump, foreground-app tracking for apps_current.
 */
class InputService : AccessibilityService() {

    companion object {
        @Volatile var instance: InputService? = null
            private set
        @Volatile var lastForegroundPackage: String? = null
            private set
        @Volatile var lastForegroundActivity: String? = null
            private set

        /** Accessibility-service enabled check, used by the setup checklist. */
        fun isEnabled(context: Context): Boolean {
            val enabled = android.provider.Settings.Secure.getString(
                context.contentResolver,
                android.provider.Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
            ) ?: return false
            return enabled.contains(context.packageName + "/" + InputService::class.java.name)
        }

        fun keyAction(key: String): Int = when (key) {
            "BACK" -> GLOBAL_ACTION_BACK
            "HOME" -> GLOBAL_ACTION_HOME
            "RECENTS" -> GLOBAL_ACTION_RECENTS
            // POWER opens the power dialog (GLOBAL_ACTION_POWER_DIALOG) —
            // the closest performGlobalAction mapping; there is no
            // power-toggle global action for a normal app.
            "POWER" -> GLOBAL_ACTION_POWER_DIALOG
            // VOLUME_UP / VOLUME_DOWN have no performGlobalAction constant;
            // CompanionServer handles them via AudioManager.adjustStreamVolume.
            else -> -1
        }
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event?.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            event.packageName?.toString()?.let { lastForegroundPackage = it }
            event.className?.toString()?.let { lastForegroundActivity = it }
        }
        MirrorService.onAccessibilityEvent(event)
    }

    override fun onInterrupt() {}

    fun tap(x: Float, y: Float, callback: (Boolean) -> Unit) {
        val path = Path().apply { moveTo(x, y) }
        val stroke = GestureDescription.StrokeDescription(path, 0, 50)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()
        dispatchGesture(gesture, object : GestureResultCallback() {
            override fun onCompleted(g: GestureDescription?) { callback(true) }
            override fun onCancelled(g: GestureDescription?) { callback(false) }
        }, null)
    }

    fun swipe(x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Long, callback: (Boolean) -> Unit) {
        val path = Path().apply { moveTo(x1, y1); lineTo(x2, y2) }
        val stroke = GestureDescription.StrokeDescription(path, 0, durationMs.coerceIn(1, 10_000))
        val gesture = GestureDescription.Builder().addStroke(stroke).build()
        dispatchGesture(gesture, object : GestureResultCallback() {
            override fun onCompleted(g: GestureDescription?) { callback(true) }
            override fun onCancelled(g: GestureDescription?) { callback(false) }
        }, null)
    }

    fun setText(text: String): Boolean {
        val node = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: rootInActiveWindow?.let { findEditable(it) }
        if (node == null) return false
        val args = Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text) }
        if (node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) return true
        // Fallback: clipboard + paste.
        return try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            cm.setPrimaryClip(ClipData.newPlainText("motomirror", text))
            node.performAction(AccessibilityNodeInfo.ACTION_PASTE)
        } catch (_: Exception) { false }
    }

    private fun findEditable(node: AccessibilityNodeInfo): AccessibilityNodeInfo? {
        if (node.isEditable) return node
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            val found = findEditable(child)
            if (found != null) return found
        }
        return null
    }

    fun performKey(key: String): Boolean {
        val action = keyAction(key)
        if (action == -1) return false
        return performGlobalAction(action)
    }

    /** UI dump in the same UIHierarchy JSON shape the Mac parses (protocol §2.4). */
    fun uiDump(): JsonValue.Arr {
        val root = rootInActiveWindow ?: return Json.arr(emptyList())
        val elements = mutableListOf<JsonValue>()
        walk(root, elements)
        return Json.arr(elements)
    }

    private fun walk(node: AccessibilityNodeInfo, out: MutableList<JsonValue>) {
        val rect = Rect()
        node.getBoundsInScreen(rect)
        val m = LinkedHashMap<String, JsonValue>()
        node.text?.toString()?.let { m["text"] = Json.str(it) }
        node.viewIdResourceName?.let { m["resourceId"] = Json.str(it) }
        node.contentDescription?.toString()?.let { m["contentDescription"] = Json.str(it) }
        node.className?.toString()?.let { m["className"] = Json.str(it) }
        m["bounds"] = Json.obj(
            "x" to Json.num(rect.left), "y" to Json.num(rect.top),
            "width" to Json.num(rect.width()), "height" to Json.num(rect.height())
        )
        m["clickable"] = Json.bool(node.isClickable)
        m["enabled"] = Json.bool(node.isEnabled)
        out.add(JsonValue.Obj(m))
        for (i in 0 until node.childCount) {
            node.getChild(i)?.let { walk(it, out) }
        }
    }

}
