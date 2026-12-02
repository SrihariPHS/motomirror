package com.srihari.motomirror

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ProtocolTest {

    private fun req(json: String) = Protocol.parseRequest(json)

    @Test fun `hello without token parses`() {
        val r = req("""{"type":"hello","client":"motomirror-mac/1.0","want":["video"]}""")
        assertEquals("hello", r.type)
        assertNull(r.obj.str("token"))
    }

    @Test fun `reply echoes string and numeric ids`() {
        val s = req("""{"type":"ping","id":"pg1","t":5}""")
        assertTrue(Protocol.pong(s, 5).contains("\"id\":\"pg1\""))
        val n = req("""{"type":"ping","id":42,"t":5}""")
        assertTrue(Protocol.pong(n, 5).contains("\"id\":42"))
        val noId = req("""{"type":"ping","t":5}""")
        assertFalse(Protocol.pong(noId, 5).contains("\"id\""))
    }

    @Test fun `error reply shape`() {
        val r = req("""{"type":"input_key","id":"k2","key":"KEYCODE_F1"}""")
        val err = Protocol.err("input_key_result", r, Protocol.Err.UNSUPPORTED, "nope")
        assertTrue(err.contains("\"ok\":false"))
        assertTrue(err.contains("\"error\":\"unsupported\""))
        assertTrue(err.contains("\"id\":\"k2\""))
    }

    @Test fun `valid quality parses, invalid maxSize rejected`() {
        val good = req("""{"type":"start_mirror","quality":{"maxSize":1440,"bitrateMbps":8,"maxFps":60,"audio":false,"screenOff":false,"stayAwake":true}}""")
        val (q, e) = Protocol.parseQuality(good)
        assertNull(e)
        assertEquals(1440, q!!.maxSize)
        assertEquals(8.0, q.bitrateMbps, 0.001)
        val bad = req("""{"type":"start_mirror","quality":{"maxSize":1000,"bitrateMbps":8,"maxFps":60}}""")
        val (q2, e2) = Protocol.parseQuality(bad)
        assertNull(q2)
        assertTrue(e2!!.contains("maxSize"))
        for (size in listOf(720, 1080, 1440, 1920)) {
            val r2 = req("""{"type":"start_mirror","quality":{"maxSize":$size,"bitrateMbps":8,"maxFps":30}}""")
            assertNull(Protocol.parseQuality(r2).second)
        }
    }

    @Test fun `input_text validation`() {
        assertNull(Protocol.validateInputText(req("""{"type":"input_text","text":"hello"}""")))
        assertTrue(Protocol.validateInputText(req("""{"type":"input_text","text":"a\nb"}"""))!!.contains("newlines"))
        assertTrue(Protocol.validateInputText(req("""{"type":"input_text","text":"${"x".repeat(2001)}"}"""))!!.contains("2000"))
        assertTrue(Protocol.validateInputText(req("""{"type":"input_text"}"""))!!.contains("missing"))
    }

    @Test fun `input_key mapped keys only`() {
        for (k in listOf("BACK", "HOME", "RECENTS", "POWER", "VOLUME_UP", "VOLUME_DOWN")) {
            assertNull(Protocol.validateKey(req("""{"type":"input_key","key":"$k"}""")))
        }
        // Protocol §7 test vector: KEYCODE_F1 → unsupported.
        val err = Protocol.validateKey(req("""{"type":"input_key","key":"KEYCODE_F1"}"""))
        assertTrue(err!!.contains("unsupported"))
    }

    @Test fun `tap and swipe validation`() {
        assertNull(Protocol.validateTap(req("""{"type":"input_tap","x":540,"y":1200}""")))
        assertTrue(Protocol.validateTap(req("""{"type":"input_tap","x":540}"""))!!.contains("missing"))
        assertNull(Protocol.validateSwipe(req("""{"type":"input_swipe","x1":0,"y1":0,"x2":100,"y2":100,"durationMs":300}""")))
    }

    @Test fun `malformed JSON is rejected`() {
        try {
            Protocol.parseRequest("{not json")
            org.junit.Assert.fail("expected exception")
        } catch (_: IllegalArgumentException) { }
        try {
            Protocol.parseRequest("""{"no_type":1}""")
            org.junit.Assert.fail("expected exception")
        } catch (_: IllegalArgumentException) { }
    }

    @Test fun `canned transcript hello_result parses`() {
        val json = """{"type":"hello_result","id":"h1","ok":true,"locked":false,"device":{"id":"moto-g85-7f3a","model":"Moto G85","manufacturer":"motorola","androidVersion":"15","sdk":35,"abi":"arm64-v8a","screen":{"width":1080,"height":2400,"density":400},"battery":{"level":72,"status":"Discharging","temperatureCelsius":28.5},"storage":{"totalBytes":274877906944,"availableBytes":198070406144}}}"""
        val v = Json.parse(json) as JsonValue.Obj
        assertEquals("Moto G85", v.obj("device")!!.str("model"))
        assertEquals(1080, v.obj("device")!!.obj("screen")!!.int("width"))
        assertEquals(72, v.obj("device")!!.obj("battery")!!.int("level"))
    }

    @Test fun `ui_dump element shape round-trips`() {
        val json = """{"type":"ui_dump_result","id":"u1","ok":true,"elements":[{"text":"Settings","resourceId":"com.android.settings:id/title","contentDescription":null,"className":"android.widget.TextView","bounds":{"x":48,"y":210,"width":984,"height":96},"clickable":true,"enabled":true}]}"""
        val v = Json.parse(json) as JsonValue.Obj
        val el = v.arr("elements")!!.items[0] as JsonValue.Obj
        assertEquals("Settings", el.str("text"))
        assertEquals(48, el.obj("bounds")!!.int("x"))
        assertTrue(el.bool("clickable") == true)
    }

    @Test fun `event encoding`() {
        val e = Protocol.event("app_changed", mapOf("package" to Json.str("com.android.chrome")))
        assertTrue(e.contains("\"name\":\"app_changed\""))
        assertTrue(e.contains("com.android.chrome"))
    }

    @Test fun `helloResult includes fcm_token only when present`() {
        val device = Json.obj("id" to Json.str("moto-g85-7f3a"), "model" to Json.str("Moto G85"))
        val r = req("""{"type":"hello","id":"h1","client":"motomirror-mac/1.0","token":"tok"}""")
        // With a token: present, and the rest of the reply is unchanged.
        val with = Json.parse(Protocol.helloResult(r, device, false, "fcm:abc123")) as JsonValue.Obj
        assertEquals("fcm:abc123", with.str("fcm_token"))
        assertEquals(false, with.bool("locked"))
        assertEquals("Moto G85", with.obj("device")!!.str("model"))
        assertTrue(Protocol.helloResult(r, device, false, "fcm:abc123").contains("\"id\":\"h1\""))
        // Without one (null / empty): absent entirely, never an empty field.
        for (missing in listOf<String?>(null, "")) {
            val v = Json.parse(Protocol.helloResult(r, device, true, missing)) as JsonValue.Obj
            assertNull(v.str("fcm_token"))
            assertFalse(Protocol.helloResult(r, device, true, missing).contains("fcm_token"))
        }
        // Default parameter (old callers) also omits it.
        assertFalse(Protocol.helloResult(r, device, false).contains("fcm_token"))
    }

    @Test fun `pairResult includes fcm_token only when present`() {
        val r = req("""{"type":"pair","id":"p1","code":"482916"}""")
        val with = Json.parse(Protocol.pairResult(r, "tok123", "fcm:xyz")) as JsonValue.Obj
        assertEquals("tok123", with.str("token"))
        assertEquals("fcm:xyz", with.str("fcm_token"))
        for (missing in listOf<String?>(null, "")) {
            val v = Json.parse(Protocol.pairResult(r, "tok123", missing)) as JsonValue.Obj
            assertEquals("tok123", v.str("token"))
            assertNull(v.str("fcm_token"))
            assertFalse(Protocol.pairResult(r, "tok123", missing).contains("fcm_token"))
        }
        assertFalse(Protocol.pairResult(r, "tok123").contains("fcm_token"))
    }

    @Test fun `unknown types are known to be ignored`() {
        assertFalse(Protocol.KNOWN_TYPES.contains("shell"))
        assertFalse(Protocol.KNOWN_TYPES.contains("logcat"))
        assertTrue(Protocol.KNOWN_TYPES.contains("hello"))
    }
}
