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
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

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
            val token = settings.token
            var host = settings.relayHost
            var port = settings.relayPort
            if (host.isEmpty() && token.isNotEmpty()) {
                status = "Looking for a relay on this network"
                val found = RelayDiscovery.discover(context)
                if (found != null) {
                    host = found.first
                    port = found.second
                }
            }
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
                val clientNonce = UUID.randomUUID().toString().replace("-", "")
                send(writer, hello(clientNonce))
                val first = JSONObject(
                    reader.readLine() ?: throw IOException("relay closed the connection")
                )
                val welcome = if (first.optString("type") == "challenge") {
                    send(
                        writer,
                        JSONObject().put("type", "auth").put(
                            "proof",
                            proof(token, first.optString("nonce"), clientNonce, "phone")
                        )
                    )
                    JSONObject(reader.readLine() ?: throw IOException("relay closed during auth"))
                } else {
                    first
                }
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

    private fun hello(clientNonce: String): JSONObject {
        val capabilities = mutableListOf("snapshot", "tap", "longPress", "swipe", "pinch", "type", "key")
        if (PhoneAccessibilityService.isRunning()) {
            capabilities += listOf("click", "scroll", "screenshot")
        }
        return JSONObject()
            .put("type", "hello")
            .put("role", "phone")
            .put("nonce", clientNonce)
            .put("protocol", 2)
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

    /** HMAC-SHA256 over the fresh server nonce, our nonce, and our role. */
    private fun proof(token: String, serverNonce: String, clientNonce: String, role: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(token.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        val digest = mac.doFinal("$serverNonce:$clientNonce:$role".toByteArray(Charsets.UTF_8))
        return digest.joinToString("") { "%02x".format(it) }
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
