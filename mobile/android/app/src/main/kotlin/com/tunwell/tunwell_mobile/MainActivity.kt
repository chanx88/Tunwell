package com.tunwell.tunwell_mobile

import android.content.Context
import android.os.BatteryManager
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channel = "tunwell/native"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channel).setMethodCallHandler { call, result ->
            when (call.method) {
                "isCharging" -> {
                    val bm = applicationContext.getSystemService(Context.BATTERY_SERVICE) as? BatteryManager
                    result.success(bm?.isCharging ?: false)
                }
                "deviceUid" -> {
                    // Android ID：同一台手机 + 同一签名下保持稳定，用于免配对重连（服务端只存其哈希）
                    val id = try {
                        Settings.Secure.getString(applicationContext.contentResolver, Settings.Secure.ANDROID_ID)
                    } catch (_: Exception) {
                        null
                    }
                    result.success(id?.trim().orEmpty())
                }
                "deviceModel" -> {
                    val manufacturer = Build.MANUFACTURER?.trim().orEmpty()
                    val model = Build.MODEL?.trim().orEmpty()
                    val label = when {
                        model.isEmpty() -> manufacturer
                        manufacturer.isEmpty() || model.startsWith(manufacturer, ignoreCase = true) -> model
                        else -> "$manufacturer $model"
                    }
                    result.success(label)
                }
                else -> result.notImplemented()
            }
        }
    }
}
