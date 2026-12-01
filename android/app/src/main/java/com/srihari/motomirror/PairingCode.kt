package com.srihari.motomirror

import java.security.SecureRandom

/**
 * 6-digit pairing code (COMPANION-PROTOCOL.md §2.1): shown in the phone UI,
 * valid for 5 minutes, then rotates. Pure logic — unit-tested.
 */
object PairingCode {
    const val VALIDITY_MS = 5 * 60 * 1000L
    private val rng = SecureRandom()

    fun generate(): String = "%06d".format(rng.nextInt(1_000_000))

    /** Exactly 6 ASCII digits; leading zeroes are valid ("004821"). */
    fun isValidFormat(code: String?): Boolean =
        code != null && code.length == 6 && code.all { it in '0'..'9' }

    fun isExpired(issuedAtMs: Long, nowMs: Long): Boolean = nowMs - issuedAtMs >= VALIDITY_MS

    fun matches(candidate: String?, current: String?, issuedAtMs: Long, nowMs: Long): Boolean {
        if (!isValidFormat(candidate) || current == null) return false
        if (isExpired(issuedAtMs, nowMs)) return false
        return candidate == current
    }
}

/** 32-byte random pairing token, base64url without padding (protocol §2.1). */
object PairingToken {
    fun generate(): String {
        val bytes = ByteArray(32)
        SecureRandom().nextBytes(bytes)
        return java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    }
}
