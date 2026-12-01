package com.srihari.motomirror

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.util.DisplayMetrics
import android.view.WindowManager

/**
 * hello_result.device — exactly the fields of DeviceDetails (Models.swift)
 * so CompanionClient.details(for:) is a direct mapping (protocol §2.1).
 */
object DeviceInfo {
    fun build(context: Context, deviceId: String): JsonValue.Obj {
        val wm = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val metrics = DisplayMetrics()
        @Suppress("DEPRECATION")
        wm.defaultDisplay.getRealMetrics(metrics)
        val battery = battery(context)
        val storage = storage()
        return Json.obj(
            "id" to Json.str(deviceId),
            "model" to Json.str(Build.MODEL),
            "manufacturer" to Json.str(Build.MANUFACTURER),
            "androidVersion" to Json.str(Build.VERSION.RELEASE),
            "sdk" to Json.num(Build.VERSION.SDK_INT),
            "abi" to Json.str(Build.SUPPORTED_ABIS.firstOrNull() ?: "unknown"),
            "screen" to Json.obj(
                "width" to Json.num(metrics.widthPixels),
                "height" to Json.num(metrics.heightPixels),
                "density" to Json.num(metrics.densityDpi)
            ),
            "battery" to battery,
            "storage" to storage
        )
    }

    private fun battery(context: Context): JsonValue.Obj {
        val intent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = intent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = intent?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
        val pct = if (level >= 0 && scale > 0) (level * 100 / scale) else -1
        val status = when (intent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1)) {
            BatteryManager.BATTERY_STATUS_CHARGING -> "Charging"
            BatteryManager.BATTERY_STATUS_FULL -> "Full"
            BatteryManager.BATTERY_STATUS_NOT_CHARGING -> "Not Charging"
            else -> "Discharging"
        }
        val tempTenths = intent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0) ?: 0
        return Json.obj(
            "level" to Json.num(pct),
            "status" to Json.str(status),
            "temperatureCelsius" to Json.num(tempTenths / 10.0)
        )
    }

    private fun storage(): JsonValue.Obj {
        val stat = StatFs(Environment.getDataDirectory().path)
        val total = stat.blockCountLong * stat.blockSizeLong
        val avail = stat.availableBlocksLong * stat.blockSizeLong
        return Json.obj("totalBytes" to Json.num(total), "availableBytes" to Json.num(avail))
    }

    fun isLowMemory(context: Context): Boolean {
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val info = ActivityManager.MemoryInfo()
        am.getMemoryInfo(info)
        return info.lowMemory
    }
}
