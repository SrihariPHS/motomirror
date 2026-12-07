package com.srihari.motomirror.companion

import android.content.Context
import android.os.Build
import org.json.JSONObject
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.IOException
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException

/**
 * One outbound, token-authenticated TCP connection to the MotoMirror relay.
 * The phone dials out, so it works from any network the phone can reach the
 * relay from - no inbound port, no wireless debugging, no USB.
 */
class RelayClient(
    private val context: Context,
    private val settings: SettingsStore,
    private val dispatcher: CommandDispatcher
) {
    @Volatile
    private var running = false

    @Volatile
    private var socket: Socket? = null

    private var thread: Thread? = null

    fun start() {
        if (running) return
        running = true
        thread = Thread({ loop() }, "motomirror-relay").also {
            it.isDaemon = true
            it.start()
        }
    }

    fun stop() {
        running = false
        try {
            socket?.close()
        } catch (_: Exception) {
        }
        status = "Stopped"
    }

    private fun loop() {
        var backoff = 1_000L
        while (running) {
            val host = settings.relayHost
            val port = settings.relayPort
            val token = settings.token
            if (host.isEmpty() || token.isEmpty()) {
                status = "Not configured"
                sleep(3_000)
                continue
            }
            try {
                status = "Connecting to $host:$port"
                val connection = Socket()
                socket = connection
                connection.connect(InetSocketAddress(host, port), 8_000)
                connection.soTimeout = 45_000
                val reader = BufferedReader(InputStreamReader(connection.getInputStream()))
                val writer = BufferedWriter(OutputStreamWriter(connection.getOutputStream()))
                send(writer, hello(token))
                val welcome = JSONObject(
                    reader.readLine() ?: throw IOException("relay closed the connection")
                )
                if (welcome.optString("type") != "welcome") {
                    throw IOException(welcome.optString("error", "relay rejected this phone"))
                }
                status = "Connected"
                backoff = 1_000L
                while (running) {
                    val line = try {
                        reader.readLine()
                    } catch (_: SocketTimeoutException) {
                        send(writer, JSONObject().put("type", "ping"))
                        continue
                    } ?: break
                    val message = JSONObject(line)
                    when (message.optString("type")) {
                        "command" -> send(writer, dispatcher.handle(message))
                        "ping" -> send(writer, JSONObject().put("type", "pong"))
                        "pong" -> Unit
                    }
                }
            } catch (error: Exception) {
                status = "Offline: ${error.message ?: error.javaClass.simpleName}"
            } finally {
                try {
                    socket?.close()
                } catch (_: Exception) {
                }
                socket = null
            }
            if (running) {
                sleep(backoff)
                backoff = (backoff * 2).coerceAtMost(120_000)
            }
        }
        status = "Stopped"
    }

    private fun hello(token: String): JSONObject {
        val capabilities = mutableListOf("snapshot", "tap", "longPress", "swipe", "pinch", "type", "key")
        if (PhoneAccessibilityService.isRunning()) {
            capabilities += listOf("click", "scroll", "screenshot")
        }
        return JSONObject()
            .put("type", "hello")
            .put("token", token)
            .put("protocol", 1)
            .put(
                "device",
                JSONObject()
                    .put("model", Build.MODEL)
                    .put("manufacturer", Build.MANUFACTURER)
                    .put("android", Build.VERSION.RELEASE)
                    .put("sdk", Build.VERSION.SDK_INT)
                    .put("accessibility", PhoneAccessibilityService.isRunning())
            )
            .put("capabilities", org.json.JSONArray(capabilities))
    }

    private fun send(writer: BufferedWriter, message: JSONObject) {
        synchronized(writer) {
            writer.write(message.toString())
            writer.write("\n")
            writer.flush()
        }
    }

    private fun sleep(milliseconds: Long) {
        try {
            Thread.sleep(milliseconds)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
    }

    companion object {
        @Volatile
        var status: String = "Stopped"
            private set
    }
}
