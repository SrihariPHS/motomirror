package com.srihari.motomirror

/**
 * Minimal JSON value model + parser/serialiser, dependency-free.
 *
 * Deliberately NOT org.json: org.json lives in android.jar as a stub in
 * JVM unit tests, so protocol code built on it cannot be unit-tested
 * without Robolectric. This parser is pure Kotlin and is covered by
 * ProtocolTest.
 */
sealed class JsonValue {
    data class Obj(val map: LinkedHashMap<String, JsonValue>) : JsonValue() {
        fun get(key: String): JsonValue? = map[key]
        fun str(key: String): String? = (map[key] as? Str)?.value
        fun bool(key: String): Boolean? = (map[key] as? Bool)?.value
        fun num(key: String): Double? = (map[key] as? Num)?.value
        fun long(key: String): Long? = (map[key] as? Num)?.value?.toLong()
        fun int(key: String): Int? = (map[key] as? Num)?.value?.toInt()
        fun obj(key: String): Obj? = map[key] as? Obj
        fun arr(key: String): Arr? = map[key] as? Arr
    }
    data class Arr(val items: List<JsonValue>) : JsonValue()
    data class Str(val value: String) : JsonValue()
    data class Num(val value: Double) : JsonValue()
    data class Bool(val value: Boolean) : JsonValue()
    object Null : JsonValue()
}

object Json {
    fun parse(text: String): JsonValue {
        val p = Parser(text)
        val v = p.value()
        p.skipWs()
        require(p.pos == text.length) { "trailing data after JSON value" }
        return v
    }

    fun obj(vararg pairs: Pair<String, JsonValue>): JsonValue.Obj {
        val m = LinkedHashMap<String, JsonValue>()
        for ((k, v) in pairs) m[k] = v
        return JsonValue.Obj(m)
    }

    fun str(s: String) = JsonValue.Str(s)
    fun num(n: Number) = JsonValue.Num(n.toDouble())
    fun bool(b: Boolean) = JsonValue.Bool(b)
    fun arr(vararg items: JsonValue) = JsonValue.Arr(items.toList())
    fun arr(items: List<JsonValue>) = JsonValue.Arr(items)

    fun stringify(v: JsonValue): String = buildString { appendValue(v) }

    private fun StringBuilder.appendValue(v: JsonValue) {
        when (v) {
            is JsonValue.Obj -> {
                append('{')
                v.map.entries.forEachIndexed { i, (k, value) ->
                    if (i > 0) append(',')
                    appendQuoted(this, k); append(':'); appendValue(value)
                }
                append('}')
            }
            is JsonValue.Arr -> {
                append('[')
                v.items.forEachIndexed { i, item ->
                    if (i > 0) append(',')
                    appendValue(item)
                }
                append(']')
            }
            is JsonValue.Str -> appendQuoted(this, v.value)
            is JsonValue.Num -> {
                val d = v.value
                if (d == d.toLong().toDouble() && d < 9.0e15) append(d.toLong().toString()) else append(d.toString())
            }
            is JsonValue.Bool -> append(v.value.toString())
            JsonValue.Null -> append("null")
        }
    }

    fun appendQuoted(sb: StringBuilder, s: String) {
        sb.append('"')
        for (c in s) {
            when (c) {
                '"' -> sb.append("\\\"")
                '\\' -> sb.append("\\\\")
                '\n' -> sb.append("\\n")
                '\r' -> sb.append("\\r")
                '\t' -> sb.append("\\t")
                '\b' -> sb.append("\\b")
                '' -> sb.append("\\f")
                else -> if (c.code < 0x20) sb.append(String.format("\\u%04x", c.code)) else sb.append(c)
            }
        }
        sb.append('"')
    }

    private class Parser(val text: String) {
        var pos = 0
        fun skipWs() { while (pos < text.length && text[pos].isWhitespace()) pos++ }
        fun value(): JsonValue {
            skipWs()
            require(pos < text.length) { "unexpected end of JSON" }
            return when (val c = text[pos]) {
                '{' -> { pos++; val m = LinkedHashMap<String, JsonValue>(); skipWs()
                    if (pos < text.length && text[pos] == '}') { pos++; return JsonValue.Obj(m) }
                    while (true) {
                        skipWs(); val k = string(); skipWs()
                        require(pos < text.length && text[pos] == ':') { "expected ':' in object" }
                        pos++; m[k] = value(); skipWs()
                        require(pos < text.length) { "unterminated object" }
                        when (text[pos]) { ',' -> { pos++; continue }; '}' -> { pos++; break }
                            else -> throw IllegalArgumentException("expected ',' or '}' in object") }
                    }
                    JsonValue.Obj(m) }
                '[' -> { pos++; val items = mutableListOf<JsonValue>(); skipWs()
                    if (pos < text.length && text[pos] == ']') { pos++; return JsonValue.Arr(items) }
                    while (true) { items.add(value()); skipWs()
                        require(pos < text.length) { "unterminated array" }
                        when (text[pos]) { ',' -> { pos++; continue }; ']' -> { pos++; break }
                            else -> throw IllegalArgumentException("expected ',' or ']' in array") }
                    }
                    JsonValue.Arr(items) }
                '"' -> JsonValue.Str(string())
                't' -> { expect("true"); JsonValue.Bool(true) }
                'f' -> { expect("false"); JsonValue.Bool(false) }
                'n' -> { expect("null"); JsonValue.Null }
                else -> number()
            }
        }
        private fun expect(s: String) {
            require(text.startsWith(s, pos)) { "invalid literal at $pos" }
            pos += s.length
        }
        private fun string(): String {
            require(text[pos] == '"') { "expected string" }
            pos++
            val sb = StringBuilder()
            while (pos < text.length) {
                val c = text[pos++]
                when (c) {
                    '"' -> return sb.toString()
                    '\\' -> {
                        require(pos < text.length) { "unterminated escape" }
                        when (val e = text[pos++]) {
                            '"' -> sb.append('"'); '\\' -> sb.append('\\'); '/' -> sb.append('/')
                            'n' -> sb.append('\n'); 'r' -> sb.append('\r'); 't' -> sb.append('\t')
                            'b' -> sb.append('\b'); 'f' -> sb.append('')
                            'u' -> {
                                require(pos + 4 <= text.length) { "bad \\u escape" }
                                sb.append(text.substring(pos, pos + 4).toInt(16).toChar()); pos += 4
                            }
                            else -> throw IllegalArgumentException("bad escape \\$e")
                        }
                    }
                    else -> sb.append(c)
                }
            }
            throw IllegalArgumentException("unterminated string")
        }
        private fun number(): JsonValue.Num {
            val start = pos
            while (pos < text.length && "-+0123456789.eE".contains(text[pos])) pos++
            require(pos > start) { "invalid number at $start" }
            return JsonValue.Num(text.substring(start, pos).toDouble())
        }
    }
}
