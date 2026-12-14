package com.ntpc.ntpc_garbage_truck

import android.content.Intent
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    companion object {
        private const val ALERT_CHANNEL = "com.ntpc.ntpc_garbage_truck/truck_alert"
    }

    private var alertChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, ALERT_CHANNEL)
        alertChannel = channel

        TruckAlertService.statusListener = { snapshot ->
            alertChannel?.invokeMethod("onStatusChanged", snapshot.toMap())
        }

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "startTracking" -> {
                    val lineId = call.argument<String>("lineId") ?: ""
                    val lineName = call.argument<String>("lineName") ?: ""
                    val targetRank = call.argument<Int>("targetRank") ?: 0
                    val stopName = call.argument<String>("stopName") ?: ""
                    val stopTime = call.argument<String>("stopTime") ?: ""
                    val stopsBefore = call.argument<Int>("stopsBeforeArrival") ?: 3
                    val routeStopsJson = call.argument<String>("routeStopsJson") ?: "[]"

                    val intent = Intent(this, TruckAlertService::class.java).apply {
                        action = TruckAlertService.ACTION_START
                        putExtra(TruckAlertService.EXTRA_LINE_ID, lineId)
                        putExtra(TruckAlertService.EXTRA_LINE_NAME, lineName)
                        putExtra(TruckAlertService.EXTRA_TARGET_RANK, targetRank)
                        putExtra(TruckAlertService.EXTRA_STOP_NAME, stopName)
                        putExtra(TruckAlertService.EXTRA_STOP_TIME, stopTime)
                        putExtra(TruckAlertService.EXTRA_STOPS_BEFORE, stopsBefore)
                        putExtra(TruckAlertService.EXTRA_ROUTE_STOPS_JSON, routeStopsJson)
                    }
                    ContextCompat.startForegroundService(this, intent)
                    result.success(true)
                }

                "stopTracking" -> {
                    val intent = Intent(this, TruckAlertService::class.java).apply {
                        action = TruckAlertService.ACTION_STOP
                    }
                    startService(intent)
                    result.success(true)
                }

                "getStatus" -> {
                    result.success(TruckAlertService.currentSnapshot.toMap())
                }

                "testAlert" -> {
                    val intent = Intent(this, TruckAlertService::class.java).apply {
                        action = TruckAlertService.ACTION_TEST
                    }
                    startService(intent)
                    result.success(true)
                }

                else -> result.notImplemented()
            }
        }
    }

    override fun onDestroy() {
        TruckAlertService.statusListener = null
        alertChannel?.setMethodCallHandler(null)
        alertChannel = null
        super.onDestroy()
    }
}
