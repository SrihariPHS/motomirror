package com.srihari.motomirror

import android.content.Context
import android.os.Build
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Last-crash capture (iteration 2). The app kept closing on launch and
 * there is no adb access to the phone, so the only way to learn the cause
 * is for the app to record its own crash and show it on the next launch.
 *
 * install() is called first thing in MainActivity.onCreate (before the
 * service starts). Any uncaught exception is written to filesDir/
 * crash-last.txt (timestamp, Android version, device, app build, full
 * stack trace) and the process then dies normally via the previous
 * handler. On the next launch MainActivity shows the saved trace instead
 * of starting the service, so it can be screenshotted and sent to the Mac.
 */
object CrashReporter {
    private const val FILE_NAME = "crash-last.txt"

    fun install(context: Context) {
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            try {
                val sw = StringWriter()
                throwable.printStackTrace(PrintWriter(sw))
                val header = "MotoMirror crash — ${SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US).format(Date())}\n" +
                    "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT}), ${Build.MANUFACTURER} ${Build.MODEL}\n" +
                    "App ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE}), thread ${thread.name}\n\n"
                File(context.filesDir, FILE_NAME).writeText(header + sw.toString())
            } catch (_: Exception) {
            }
            previous?.uncaughtException(thread, throwable)
        }
    }

    fun readLastCrash(context: Context): String? {
        val f = File(context.filesDir, FILE_NAME)
        return if (f.exists()) f.readText() else null
    }

    fun clearLastCrash(context: Context) {
        try { File(context.filesDir, FILE_NAME).delete() } catch (_: Exception) {}
    }
}
