package com.srihari.motomirror.companion

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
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
import java.util.concurrent.atomic.AtomicInteger
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * One outbound, challenge-authenticated TCP connection to the MotoMirror
 * relay. The phone dials out, so it works from any network the phone can
 * reach the relay from - no inbound port, no wireless debugging, no USB.
 */
class RelayClient(
    private val context: Context,
    private val settings: SettingsStore,
    private val dispatcher: CommandDispatcher
) {
    enum class State { STOPPED, NOT_CONFIGURED, CONNECTING, CONNECTED, RETRYING }

    data class Status(
        val state: State,
        val detail: String = "",
        val retrySeconds: Int = 0,
        val host: String = "",
        val port: Int = 0
    ) {
        val summary: String
            get() = when (state) {
                State.CONNECTED -> "Connected"
                State.CONNECTING -> detail.ifEmpty { "Connecting" }
                State.RETRYING -> "Retrying in ${retrySeconds}s" +
                    if (detail.isNotEmpty()) ": $detail" else ""
                State.NOT_CONFIGURED -> "Not configured"
                State.STOPPED -> "Stopped"
            }
    }

    private val generation = GENERATION.incrementAndGet()

    @Volatile
    private var running = false

    @Volatile
    private var socket: Socket? = null

    private var thread: Thread? = null
    private val waitLock = Object()
    private var retryRequested = false
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var discovered: Pair<String, Int>? = null
    private var backoff = 1_000L

    fun start() {
        if (running) return
        running = true
        registerNetworkCallback()
        thread = Thread({ loop() }, "motomirror-relay").also {
            it.isDaemon = true
            it.start()
        }
    }

    fun stop() {
        running = false
        retryNow()
        try {
            socket?.close()
        } catch (_: Exception) {
        }
        unregisterNetworkCallback()
        if (generation == GENERATION.get()) {
            latestStatus = Status(State.STOPPED)
        }
    }

    /** Skip the backoff wait and try again immediately. */
    fun retryNow() {
        synchronized(waitLock) {
            retryRequested = true
            waitLock.notifyAll()
        }
        try {
            socket?.close()
        } catch (_: Exception) {
        }
    }

    private fun loop() {
        var backoff = 1_000L
        while (running) {
            val token = settings.token
            if (token.isEmpty()) {
                publish(State.NOT_CONFIGURED, "Enter the relay address and token, or pair with a code")
                pause(3_000, State.NOT_CONFIGURED, "Enter the relay address and token")
                continue
            }
            // Try every known address: LAN at home, Tailscale anywhere.
            var candidates = candidateHosts()
            if (candidates.isEmpty()) {
                publish(State.CONNECTING, "Looking for a relay on this network")
                val found = discovered ?: RelayDiscovery.discover(context)?.also { discovered = it }
                if (found != null) candidates = listOf(found)
            }
            if (candidates.isEmpty()) {
                publish(State.NOT_CONFIGURED, "Enter the relay address and token, or pair with a code")
                pause(3_000, State.NOT_CONFIGURED, "Enter the relay address and token")
                continue
            }
            var lastFailure: String? = null
            for ((host, port) in candidates) {
                if (!running) break
                try {
                    connectOnce(host, port, token)
                    // Only returns when the service is stopping.
                    backoff = 1_000L
                    lastFailure = null
                    break
                } catch (error: Exception) {
                    lastFailure = "${error.message ?: error.javaClass.simpleName} ($host:$port)"
                } finally {
                    try {
                        socket?.close()
                    } catch (_: Exception) {
                    }
                    socket = null
                }
            }
            if (running && lastFailure != null) {
                val seconds = (backoff / 1000).toInt()
                publish(State.RETRYING, lastFailure, seconds)
                pause(backoff, State.RETRYING, lastFailure)
                backoff = (backoff * 2).coerceAtMost(120_000)
            }
        }
        if (generation == GENERATION.get()) latestStatus = Status(State.STOPPED)
    }

    /** Relay host may hold several addresses, separated by comma, semicolon or space. */
    private fun candidateHosts(): List<Pair<String, Int>> {
        val hosts = settings.relayHost
            .split(',', ';', ' ')
            .map { it.trim() }
            .filter { it.isNotEmpty() }
        val list = hosts.map { it to settings.relayPort }.toMutableList()
        val found = discovered
        if (found != null && list.none { it.first == found.first && it.second == found.second }) {
            list.add(found)
        }
        return list
    }

    private fun connectOnce(host: String, port: Int, token: String) {
        publish(State.CONNECTING, "Connecting to $host:$port", host = host, port = port)
        val connection = Socket()
        socket = connection
        connection.tcpNoDelay = true
        connection.connect(InetSocketAddress(host, port), 8_000)
        connection.soTimeout = 45_000
        val reader = BufferedReader(InputStreamReader(connection.getInputStream()))
        val writer = BufferedWriter(OutputStreamWriter(connection.getOutputStream()))

        val clientNonce = UUID.randomUUID().toString().replace("-", "")
        send(writer, hello(clientNonce))
        val first = JSONObject(reader.readLine() ?: throw IOException("relay closed the connection"))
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
        backoff = 1_000L
        publish(State.CONNECTED, "Connected", host = host, port = port)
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
        throw IOException("relay connection ended")
    }

    private fun hello(clientNonce: String): JSONObject {
        val capabilities = mutableListOf("snapshot", "tap", "longPress", "swipe", "pinch", "type", "key")
        if (PhoneAccessibilityService.isRunning()) {
            capabilities += listOf("click", "scroll", "screenshot", "unlock")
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

    /** Waits, but wakes early on retryNow(), and keeps the countdown visible. */
    private fun pause(
        milliseconds: Long,
        state: State,
        detail: String,
        host: String = "",
        port: Int = 0
    ) {
        val deadline = System.currentTimeMillis() + milliseconds
        synchronized(waitLock) {
            while (running && !retryRequested) {
                val left = deadline - System.currentTimeMillis()
                if (left <= 0) break
                publish(state, detail, ((left + 999) / 1000).toInt(), host, port)
                waitLock.wait(minOf(left, 1_000L))
            }
            retryRequested = false
        }
    }

    private fun publish(
        state: State,
        detail: String = "",
        retrySeconds: Int = 0,
        host: String = "",
        port: Int = 0
    ) {
        if (generation == GENERATION.get()) {
            latestStatus = Status(state, detail, retrySeconds, host, port)
        }
    }

    private fun registerNetworkCallback() {
        if (networkCallback != null) return
        val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                retryNow()
            }

            override fun onLost(network: Network) {
                try {
                    socket?.close()
                } catch (_: Exception) {
                }
            }
        }
        try {
            manager.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        } catch (_: Exception) {
        }
    }

    private fun unregisterNetworkCallback() {
        val callback = networkCallback ?: return
        networkCallback = null
        val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        try {
            manager?.unregisterNetworkCallback(callback)
        } catch (_: Exception) {
        }
    }

    companion object {
        private val GENERATION = AtomicInteger(0)

        @Volatile
        var latestStatus: Status = Status(State.STOPPED)
            private set
    }
}
