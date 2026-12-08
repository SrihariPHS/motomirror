package com.srihari.motomirror.companion

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.util.Log
import android.view.WindowManager

/**
 * Consent-based unlock. It wakes the screen and asks the system to dismiss the
 * keyguard. On a secure lock the system shows its own PIN/pattern/biometric
 * prompt: the user unlocks, and the agent never sees the credential.
 */
class UnlockActivity : Activity() {
    private var requested = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setShowWhenLocked(true)
        setTurnScreenOn(true)
        window.addFlags(
            WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON or
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
        )
    }

    override fun onResume() {
        super.onResume()
        if (requested) return
        requested = true
        val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        val locked = keyguard.isKeyguardLocked
        val secure = keyguard.isDeviceSecure
        Log.i(TAG, "unlock requested locked=$locked secure=$secure")
        if (!locked) {
            finish()
            return
        }
        if (secure) {
            // The documented consent prompt: the user confirms their own
            // screen lock; the result only tells us OK or cancelled.
            val confirm = keyguard.createConfirmDeviceCredentialIntent(
                "Unlock MotoMirror",
                "Confirm your screen lock so your agent can continue."
            )
            if (confirm != null) {
                startActivityForResult(confirm, REQUEST_CONFIRM)
                return
            }
        }
        keyguard.requestDismissKeyguard(
            this,
            object : KeyguardManager.KeyguardDismissCallback() {
                override fun onDismissSucceeded() {
                    Log.i(TAG, "dismiss succeeded")
                    finish()
                }

                override fun onDismissError() {
                    Log.i(TAG, "dismiss error")
                    finish()
                }

                override fun onDismissCancelled() {
                    Log.i(TAG, "dismiss cancelled")
                    finish()
                }
            }
        )
    }

    @Deprecated("The confirm-credential intent is result-based by design.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_CONFIRM) {
            Log.i(TAG, "confirm result=$resultCode")
            finish()
        }
    }

    companion object {
        private const val TAG = "MotoMirrorUnlock"
        private const val REQUEST_CONFIRM = 42
    }
}
