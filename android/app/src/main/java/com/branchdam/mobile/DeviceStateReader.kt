package com.branchdam.mobile

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.StatFs

/**
 * The phone's storage, battery and connection, as the core's telemetry
 * report (BindingSetDeviceState) wants them. [networkType] is "wifi",
 * "cellular" or "none".
 */
data class DeviceState(
    val platform: String,
    val deviceName: String,
    val totalBytes: Long,
    val freeBytes: Long,
    val batteryLevel: Int,
    val isCharging: Boolean,
    val networkType: String,
)

object DeviceStateReader {
    /** Reads the current figures; a source that cannot be read reports 0 / "none". */
    fun read(context: Context): DeviceState {
        val battery = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = battery?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = battery?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val status = battery?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val (total, free) = storage()
        return DeviceState(
            platform = "android",
            deviceName = Build.MODEL ?: "",
            totalBytes = total,
            freeBytes = free,
            batteryLevel = batteryPercent(level, scale),
            isCharging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                status == BatteryManager.BATTERY_STATUS_FULL,
            networkType = network(context),
        )
    }

    /** Battery percent from the sticky intent's level and scale; 0 when unknown. */
    internal fun batteryPercent(level: Int, scale: Int): Int =
        if (level < 0 || scale <= 0) 0 else (level * 100 / scale).coerceIn(0, 100)

    private fun storage(): Pair<Long, Long> = try {
        val fs = StatFs(Environment.getExternalStorageDirectory().path)
        fs.totalBytes to fs.availableBytes
    } catch (_: Throwable) {
        0L to 0L
    }

    private fun network(context: Context): String = try {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val caps = cm.getNetworkCapabilities(cm.activeNetwork)
        when {
            caps == null -> "none"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            else -> "none"
        }
    } catch (_: Throwable) {
        "none"
    }
}
