package com.srihari.motomirror.companion

import android.content.Context
import org.json.JSONObject
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.InetSocketAddress
import java.net.Socket

/** Redeems a one-time pairing code for the relay token. */
object RelayPairing {
    data class Paired(val host: String, val port: Int, val token: String)

    fun pair(host: String, port: Int, code: String, timeoutMs: Int = 8_000): String? {
        return try {
            Socket().use { socket ->
                socket.tcpNoDelay = true
                socket.connect(InetSocketAddress(host, port), 5_000)
                socket.soTimeout = timeoutMs
                val writer = BufferedWriter(OutputStreamWriter(socket.getOutputStream()))
                val reader = BufferedReader(InputStreamReader(socket.getInputStream()))
                writer.write(JSONObject().put("type", "pair").put("code", code).toString())
                writer.write("\n")
                writer.flush()
                val reply = JSONObject(reader.readLine() ?: return null)
                if (reply.optString("type") == "paired") {
                    reply.optString("token").takeIf { it.isNotEmpty() }
                } else {
                    null
                }
            }
        } catch (_: Exception) {
            null
        }
    }

    /** Finds the relay over Bonjour, then redeems the code. */
    fun discoverAndPair(context: Context, code: String): Paired? {
        val found = RelayDiscovery.discover(context) ?: return null
        val token = pair(found.first, found.second, code) ?: return null
        return Paired(found.first, found.second, token)
    }
}
