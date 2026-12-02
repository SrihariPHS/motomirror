package com.srihari.motomirror

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build

/**
 * NSD advertisement: _motomirror._tcp, TXT id=<device-id>, model=<model>,
 * ver=1 (protocol §0). Registration only; no discovery is needed on the phone.
 */
class Discovery(private val context: Context, private val deviceId: String) {
    private var nsd: NsdManager? = null
    private var listener: NsdManager.RegistrationListener? = null
    var registeredName: String? = null
        private set

    fun start(port: Int) {
        stop()
        val manager = context.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        nsd = manager
        val info = NsdServiceInfo().apply {
            serviceName = "MotoMirror-$deviceId"
            serviceType = Protocol.NSD_SERVICE_TYPE
            setPort(port)
            setAttribute("id", deviceId)
            setAttribute("model", Build.MODEL)
            setAttribute("ver", "1")
        }
        val l = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(svc: NsdServiceInfo) { registeredName = svc.serviceName }
            override fun onRegistrationFailed(svc: NsdServiceInfo, errorCode: Int) { registeredName = null }
            override fun onServiceUnregistered(svc: NsdServiceInfo) { registeredName = null }
            override fun onUnregistrationFailed(svc: NsdServiceInfo, errorCode: Int) {}
        }
        listener = l
        try {
            manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, l)
        } catch (e: Exception) {
            // NSD can be unavailable on some devices/ROMs; the listener
            // still works without discovery, so never crash startup for it.
            android.util.Log.w("Discovery", "NSD registerService failed; discovery disabled", e)
            listener = null
            nsd = null
        }
    }

    fun stop() {
        try { listener?.let { nsd?.unregisterService(it) } } catch (_: Exception) {}
        listener = null
        nsd = null
        registeredName = null
    }
}
