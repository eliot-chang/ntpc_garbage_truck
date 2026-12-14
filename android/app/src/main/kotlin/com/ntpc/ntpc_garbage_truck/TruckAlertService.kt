package com.ntpc.ntpc_garbage_truck

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.location.Location
import android.media.AudioAttributes
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import androidx.core.app.NotificationCompat
import org.json.JSONArray
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

data class TrackingSnapshot(
    val active: Boolean = false,
    val lineId: String? = null,
    val lineName: String? = null,
    val targetRank: Int? = null,
    val stopName: String? = null,
    val stopTime: String? = null,
    val stopsBeforeArrival: Int = 3,
    val stopsAway: Int? = null,
    val truckLocation: String? = null,
    val state: String = "idle", // idle, tracking, triggered, passed, timeout, stopped
    val message: String = ""
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "active" to active,
        "lineId" to lineId,
        "lineName" to lineName,
        "targetRank" to targetRank,
        "stopName" to stopName,
        "stopTime" to stopTime,
        "stopsBeforeArrival" to stopsBeforeArrival,
        "stopsAway" to stopsAway,
        "truckLocation" to truckLocation,
        "state" to state,
        "message" to message
    )
}

/**
 * 單次啟動的「新北市垃圾車等車雷達」Foreground Service：
 * - 每 30 秒輪詢新北市環保局即時 GPS API
 * - 鎖螢幕 / 背景皆可正常運作
 * - 車輛進入目標站點前 N 站（預設 3 站）且在路線 500m 內 → 強震動 3 下＋高優先通知並自動結束
 * - 超過 2 小時或已過站 2 站以上自動停止，避免忘記關耗電
 */
class TruckAlertService : Service() {

    companion object {
        const val ACTION_START = "com.ntpc.ntpc_garbage_truck.ACTION_START_ALERT"
        const val ACTION_STOP = "com.ntpc.ntpc_garbage_truck.ACTION_STOP_ALERT"
        const val ACTION_TEST = "com.ntpc.ntpc_garbage_truck.ACTION_TEST_ALERT"

        const val EXTRA_LINE_ID = "lineId"
        const val EXTRA_LINE_NAME = "lineName"
        const val EXTRA_TARGET_RANK = "targetRank"
        const val EXTRA_STOP_NAME = "stopName"
        const val EXTRA_STOP_TIME = "stopTime"
        const val EXTRA_STOPS_BEFORE = "stopsBeforeArrival"
        const val EXTRA_ROUTE_STOPS_JSON = "routeStopsJson"

        private const val ONGOING_CHANNEL_ID = "truck_tracking_ongoing"
        private const val OLD_ALERT_CHANNEL_V2 = "truck_arrival_alert_v2"
        private const val OLD_ALERT_CHANNEL_V3 = "truck_arrival_alert_v3"
        private const val ALERT_CHANNEL_ID = "truck_arrival_alert_v4"
        private const val ONGOING_NOTIF_ID = 7001
        private const val ALERT_NOTIF_ID = 7002

        private const val POLL_INTERVAL_SEC = 30L
        private const val MAX_TRACKING_MS = 2 * 60 * 60 * 1000L // 2 小時安全上限
        private const val RECENT_GPS_MS = 10 * 60 * 1000L // 10 分鐘內回報才算有效
        private const val MAX_ROUTE_DISTANCE_METERS = 500f // 超過 500m 視為未上線/停車場

        private const val NTPC_CSV_URL =
            "https://data.ntpc.gov.tw/api/datasets/28ab4122-60e1-4065-98e5-abccb69aaca6/csv?page=0&size=500"
        private const val NTPC_JSON_URL =
            "https://data.ntpc.gov.tw/api/datasets/28ab4122-60e1-4065-98e5-abccb69aaca6/json?size=500"

        private val VIBRATION_PATTERN = longArrayOf(0, 600, 250, 600, 250, 800)

        @Volatile
        var currentSnapshot: TrackingSnapshot = TrackingSnapshot()
            private set

        @Volatile
        var statusListener: ((TrackingSnapshot) -> Unit)? = null

        private val mainHandler = Handler(Looper.getMainLooper())

        fun publishSnapshot(snapshot: TrackingSnapshot) {
            currentSnapshot = snapshot
            mainHandler.post {
                statusListener?.invoke(snapshot)
            }
        }
    }

    private data class StopPoint(val rank: Int, val lat: Double, val lng: Double)
    private data class LiveTruck(
        val lineId: String,
        val location: String,
        val lat: Double,
        val lng: Double,
        val timestampMs: Long
    )

    private var scheduler: ScheduledExecutorService? = null
    private var pollTask: ScheduledFuture<*>? = null

    private var lineId: String = ""
    private var lineName: String = ""
    private var targetRank: Int = 0
    private var stopName: String = ""
    private var stopTime: String = ""
    private var stopsBeforeArrival: Int = 3
    private var routeStops: List<StopPoint> = emptyList()
    private var startedAtMs: Long = 0L

    override fun onCreate() {
        super.onCreate()
        ensureNotificationChannels()
        scheduler = Executors.newSingleThreadScheduledExecutor()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_TEST) {
            triggerStrongVibration()
            showArrivalAlertNotification(
                title = "🚛 到站提醒測試（前 3 站）",
                body = "測試少女的祈禱通知音與強震動效果（點擊或滑掉通知即可停止播放）"
            )
            if (!currentSnapshot.active) {
                stopSelf()
            }
            return START_NOT_STICKY
        }

        if (intent == null || intent.action == ACTION_STOP) {
            stopTracking(
                state = "stopped",
                message = "已取消到站提醒"
            )
            return START_NOT_STICKY
        }

        if (intent.action == ACTION_START) {
            lineId = intent.getStringExtra(EXTRA_LINE_ID) ?: ""
            lineName = intent.getStringExtra(EXTRA_LINE_NAME) ?: ""
            targetRank = intent.getIntExtra(EXTRA_TARGET_RANK, 0)
            stopName = intent.getStringExtra(EXTRA_STOP_NAME) ?: ""
            stopTime = intent.getStringExtra(EXTRA_STOP_TIME) ?: ""
            stopsBeforeArrival = intent.getIntExtra(EXTRA_STOPS_BEFORE, 3).coerceIn(1, 10)
            routeStops = parseRouteStops(intent.getStringExtra(EXTRA_ROUTE_STOPS_JSON) ?: "[]")
            startedAtMs = System.currentTimeMillis()

            if (lineId.isEmpty() || routeStops.isEmpty()) {
                stopTracking(state = "stopped", message = "缺少路線資料，無法啟動追蹤")
                return START_NOT_STICKY
            }

            val initialNotif = buildOngoingNotification(
                title = "到站提醒：$lineName",
                body = "目標 $stopName（$stopTime）・前 $stopsBeforeArrival 站提醒"
            )
            startForegroundCompat(initialNotif)

            publishSnapshot(
                TrackingSnapshot(
                    active = true,
                    lineId = lineId,
                    lineName = lineName,
                    targetRank = targetRank,
                    stopName = stopName,
                    stopTime = stopTime,
                    stopsBeforeArrival = stopsBeforeArrival,
                    state = "tracking",
                    message = "正在查詢即時 GPS 位置..."
                )
            )

            pollTask?.cancel(true)
            pollTask = scheduler?.scheduleWithFixedDelay(
                { pollOnce() },
                0L,
                POLL_INTERVAL_SEC,
                TimeUnit.SECONDS
            )
        }

        return START_NOT_STICKY
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                ONGOING_NOTIF_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(ONGOING_NOTIF_ID, notification)
        }
    }

    private fun pollOnce() {
        try {
            if (System.currentTimeMillis() - startedAtMs > MAX_TRACKING_MS) {
                stopTracking(
                    state = "timeout",
                    message = "追蹤已超過 2 小時，自動結束省電"
                )
                return
            }

            val trucks = fetchLiveTrucksForLine(lineId)
            val nowMs = System.currentTimeMillis()
            val recentTrucks = trucks.filter {
                it.lat != 0.0 && it.lng != 0.0 && (nowMs - it.timestampMs) in -60_000L..RECENT_GPS_MS
            }

            if (recentTrucks.isEmpty()) {
                val msg = "等待發車中（目標 $stopName $stopTime）"
                updateOngoingNotification("等待發車：$lineName", msg)
                publishSnapshot(
                    TrackingSnapshot(
                        active = true,
                        lineId = lineId,
                        lineName = lineName,
                        targetRank = targetRank,
                        stopName = stopName,
                        stopTime = stopTime,
                        stopsBeforeArrival = stopsBeforeArrival,
                        state = "tracking",
                        message = msg
                    )
                )
                return
            }

            // 找出在路線 500m 內、且最接近目標站的車輛
            data class Match(val truck: LiveTruck, val nearestRank: Int, val stopsAway: Int)
            val matches = mutableListOf<Match>()
            val distBuf = FloatArray(1)

            for (truck in recentTrucks) {
                var nearestRank: Int? = null
                var minDist = Float.MAX_VALUE
                for (stop in routeStops) {
                    Location.distanceBetween(truck.lat, truck.lng, stop.lat, stop.lng, distBuf)
                    if (distBuf[0] < minDist) {
                        minDist = distBuf[0]
                        nearestRank = stop.rank
                    }
                }
                if (nearestRank != null && minDist <= MAX_ROUTE_DISTANCE_METERS) {
                    matches.add(Match(truck, nearestRank, targetRank - nearestRank))
                }
            }

            if (matches.isEmpty()) {
                val msg = "車輛尚未進入路線範圍（距路線 > 500m）"
                updateOngoingNotification("等待上線：$lineName", msg)
                publishSnapshot(
                    TrackingSnapshot(
                        active = true,
                        lineId = lineId,
                        lineName = lineName,
                        targetRank = targetRank,
                        stopName = stopName,
                        stopTime = stopTime,
                        stopsBeforeArrival = stopsBeforeArrival,
                        state = "tracking",
                        message = msg
                    )
                )
                return
            }

            // 優先挑尚未過站且最接近的車
            val best = matches
                .filter { it.stopsAway >= 0 }
                .minByOrNull { it.stopsAway }
                ?: matches.maxByOrNull { it.stopsAway }!!

            val stopsAway = best.stopsAway
            val locText = best.truck.location.ifBlank { "行駛中" }

            when {
                stopsAway in 0..stopsBeforeArrival -> {
                    // 命中前 X 站 → 強震動＋高優先通知，並自動結束單次追蹤
                    val title = if (stopsAway == 0) {
                        "🚛 垃圾車已抵達附近！"
                    } else {
                        "🚛 垃圾車還有 $stopsAway 站！"
                    }
                    val body = "$lineName 目前約在「$locText」，即將到達 $stopName（$stopTime）"
                    triggerStrongVibration()
                    showArrivalAlertNotification(title, body)
                    stopTracking(
                        state = "triggered",
                        stopsAway = stopsAway,
                        truckLocation = locText,
                        message = body
                    )
                }

                stopsAway > stopsBeforeArrival -> {
                    val title = "$lineName・剩 $stopsAway 站"
                    val body = "目前在「$locText」・前 $stopsBeforeArrival 站提醒"
                    updateOngoingNotification(title, body)
                    publishSnapshot(
                        TrackingSnapshot(
                            active = true,
                            lineId = lineId,
                            lineName = lineName,
                            targetRank = targetRank,
                            stopName = stopName,
                            stopTime = stopTime,
                            stopsBeforeArrival = stopsBeforeArrival,
                            stopsAway = stopsAway,
                            truckLocation = locText,
                            state = "tracking",
                            message = "目前約在「$locText」，距離 $stopsAway 站"
                        )
                    )
                }

                stopsAway <= -2 -> {
                    // 已過站 2 站以上，自動結束追蹤
                    stopTracking(
                        state = "passed",
                        stopsAway = stopsAway,
                        truckLocation = locText,
                        message = "$lineName 已過站，已自動結束追蹤"
                    )
                }

                else -> {
                    // stopsAway == -1（剛過本站 1 站，可能剛在門口停靠或 GPS 飄移）
                    val title = "$lineName・車輛剛通過附近"
                    val body = "目前在「$locText」・目標 $stopName"
                    updateOngoingNotification(title, body)
                    publishSnapshot(
                        TrackingSnapshot(
                            active = true,
                            lineId = lineId,
                            lineName = lineName,
                            targetRank = targetRank,
                            stopName = stopName,
                            stopTime = stopTime,
                            stopsBeforeArrival = stopsBeforeArrival,
                            stopsAway = stopsAway,
                            truckLocation = locText,
                            state = "tracking",
                            message = "車輛剛通過附近（$locText）"
                        )
                    )
                }
            }
        } catch (_: Exception) {
            // 網路暫時異常不中斷追蹤，下次 30 秒再試
        }
    }

    private fun stopTracking(
        state: String,
        stopsAway: Int? = null,
        truckLocation: String? = null,
        message: String
    ) {
        pollTask?.cancel(true)
        pollTask = null
        publishSnapshot(
            TrackingSnapshot(
                active = false,
                lineId = null,
                lineName = lineName.ifEmpty { null },
                targetRank = null,
                stopName = stopName.ifEmpty { null },
                stopTime = stopTime.ifEmpty { null },
                stopsBeforeArrival = stopsBeforeArrival,
                stopsAway = stopsAway,
                truckLocation = truckLocation,
                state = state,
                message = message
            )
        )
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun triggerStrongVibration() {
        try {
            val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
                vm.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
            }
            if (!vibrator.hasVibrator()) return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                vibrator.vibrate(VibrationEffect.createWaveform(VIBRATION_PATTERN, -1))
            } else {
                @Suppress("DEPRECATION")
                vibrator.vibrate(VIBRATION_PATTERN, -1)
            }
        } catch (_: Exception) {
        }
    }

    private fun resolveAlertSoundUri(): Uri? {
        val resId = resources.getIdentifier("truck_alert_sound", "raw", packageName)
        if (resId == 0) return null
        return Uri.parse("android.resource://$packageName/$resId")
    }

    private fun ensureNotificationChannels() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        // 移除舊版頻道，確保系統套用新版鬧鐘音軌（USAGE_ALARM）
        nm.deleteNotificationChannel(OLD_ALERT_CHANNEL_V2)
        nm.deleteNotificationChannel(OLD_ALERT_CHANNEL_V3)

        val ongoingChannel = NotificationChannel(
            ONGOING_CHANNEL_ID,
            "垃圾車等車追蹤",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "單次啟動等車時顯示目前距離站數（靜音常駐）"
            setShowBadge(false)
        }
        nm.createNotificationChannel(ongoingChannel)

        val alertChannel = NotificationChannel(
            ALERT_CHANNEL_ID,
            "垃圾車到站音樂與震動提醒",
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            description = "新北市垃圾車進入前 3 站時以鬧鐘音軌播放少女的祈禱並強震動"
            enableVibration(true)
            vibrationPattern = VIBRATION_PATTERN
            val soundUri = resolveAlertSoundUri()
            if (soundUri != null) {
                val audioAttrs = AudioAttributes.Builder()
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .build()
                setSound(soundUri, audioAttrs)
            }
        }
        nm.createNotificationChannel(alertChannel)
    }

    private fun buildOngoingNotification(title: String, body: String): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPending = PendingIntent.getActivity(
            this,
            100,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val stopIntent = Intent(this, TruckAlertService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPending = PendingIntent.getService(
            this,
            101,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, ONGOING_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(body)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setContentIntent(openPending)
            .addAction(0, "取消追蹤", stopPending)
            .build()
    }

    private fun updateOngoingNotification(title: String, body: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(ONGOING_NOTIF_ID, buildOngoingNotification(title, body))
    }

    private fun showArrivalAlertNotification(title: String, body: String) {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPending = PendingIntent.getActivity(
            this,
            200,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val builder = NotificationCompat.Builder(this, ALERT_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setVibrate(VIBRATION_PATTERN)
            .setAutoCancel(true)
            .setContentIntent(openPending)

        val soundUri = resolveAlertSoundUri()
        if (soundUri != null) {
            builder.setSound(soundUri)
        }

        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(ALERT_NOTIF_ID, builder.build())
    }

    private fun parseRouteStops(rawJson: String): List<StopPoint> {
        val arr = JSONArray(rawJson)
        val result = ArrayList<StopPoint>(arr.length())
        for (i in 0 until arr.length()) {
            val item = arr.getJSONArray(i)
            result.add(StopPoint(item.getInt(0), item.getDouble(1), item.getDouble(2)))
        }
        return result
    }

    private fun fetchLiveTrucksForLine(targetLineId: String): List<LiveTruck> {
        // 1. 優先走 CSV API（較不被 WAF 擋）
        val csvBody = httpGet(NTPC_CSV_URL)
        if (csvBody != null && !csvBody.trimStart().startsWith("<")) {
            val parsed = parseNtpcCsv(csvBody, targetLineId)
            if (parsed.isNotEmpty()) return parsed
        }
        // 2. Fallback JSON API
        val jsonBody = httpGet(NTPC_JSON_URL)
        if (jsonBody != null && jsonBody.trimStart().startsWith("[")) {
            return parseNtpcJson(jsonBody, targetLineId)
        }
        return emptyList()
    }

    private fun httpGet(urlStr: String): String? {
        var conn: HttpURLConnection? = null
        return try {
            conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
                connectTimeout = 12_000
                readTimeout = 12_000
                requestMethod = "GET"
            }
            if (conn.responseCode != 200) return null
            BufferedReader(InputStreamReader(conn.inputStream, Charsets.UTF_8)).use { it.readText() }
        } catch (_: Exception) {
            null
        } finally {
            conn?.disconnect()
        }
    }

    private fun parseNtpcCsv(csv: String, targetLineId: String): List<LiveTruck> {
        val clean = csv.removePrefix("\uFEFF")
        val lines = clean.split('\n')
        if (lines.size < 2) return emptyList()
        val headers = splitCsvLine(lines.first().trim()).map { it.lowercase(Locale.US) }
        val lineIdx = headers.indexOf("lineid")
        val timeIdx = headers.indexOf("time")
        val locIdx = headers.indexOf("location")
        val lngIdx = headers.indexOf("longitude")
        val latIdx = headers.indexOf("latitude")
        if (lineIdx < 0 || lngIdx < 0 || latIdx < 0) return emptyList()

        val result = mutableListOf<LiveTruck>()
        for (i in 1 until lines.size) {
            val raw = lines[i].trim()
            if (raw.isEmpty()) continue
            val cols = splitCsvLine(raw)
            if (cols.size <= maxOf(lineIdx, lngIdx, latIdx)) continue
            if (cols[lineIdx] != targetLineId) continue
            val lat = cols[latIdx].toDoubleOrNull() ?: continue
            val lng = cols[lngIdx].toDoubleOrNull() ?: continue
            val ts = if (timeIdx in cols.indices) parseNtpcTime(cols[timeIdx]) else 0L
            val loc = if (locIdx in cols.indices) cols[locIdx] else ""
            result.add(LiveTruck(targetLineId, loc, lat, lng, ts))
        }
        return result
    }

    private fun parseNtpcJson(json: String, targetLineId: String): List<LiveTruck> {
        val arr = JSONArray(json)
        val result = mutableListOf<LiveTruck>()
        for (i in 0 until arr.length()) {
            val obj = arr.getJSONObject(i)
            if (obj.optString("lineid") != targetLineId) continue
            val lat = obj.optString("latitude").toDoubleOrNull() ?: continue
            val lng = obj.optString("longitude").toDoubleOrNull() ?: continue
            val ts = parseNtpcTime(obj.optString("time"))
            val loc = obj.optString("location")
            result.add(LiveTruck(targetLineId, loc, lat, lng, ts))
        }
        return result
    }

    private fun splitCsvLine(line: String): List<String> {
        val out = mutableListOf<String>()
        val sb = StringBuilder()
        var inQuotes = false
        var i = 0
        while (i < line.length) {
            val ch = line[i]
            when {
                ch == '"' -> {
                    if (inQuotes && i + 1 < line.length && line[i + 1] == '"') {
                        sb.append('"')
                        i++
                    } else {
                        inQuotes = !inQuotes
                    }
                }
                ch == ',' && !inQuotes -> {
                    out.add(sb.toString().trim())
                    sb.clear()
                }
                else -> sb.append(ch)
            }
            i++
        }
        out.add(sb.toString().trim())
        return out
    }

    private fun parseNtpcTime(raw: String): Long {
        if (raw.isBlank()) return 0L
        val normalized = raw.trim().replace('-', '/')
        return try {
            val fmt = SimpleDateFormat("yyyy/MM/dd HH:mm:ss", Locale.US).apply {
                timeZone = TimeZone.getTimeZone("Asia/Taipei")
            }
            fmt.parse(normalized)?.time ?: 0L
        } catch (_: Exception) {
            0L
        }
    }

    override fun onDestroy() {
        pollTask?.cancel(true)
        scheduler?.shutdownNow()
        scheduler = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
