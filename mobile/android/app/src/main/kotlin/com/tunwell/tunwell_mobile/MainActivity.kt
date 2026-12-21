package com.tunwell.tunwell_mobile

import android.content.Context
import android.os.BatteryManager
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
                else -> result.notImplemented()
            }
        }
    }
}
