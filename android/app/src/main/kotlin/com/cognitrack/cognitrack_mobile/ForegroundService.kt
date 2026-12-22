package com.cognitrack.cognitrack_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import kotlinx.coroutines.*


/**
 * Queries UsageStatsManager in Kotlin under an active account grant.
 * No Flutter engine or SQLite handle belongs to the service. Events are held
 * in OwnedUsageBuffer until the owning Dart session drains them.
 * A process restart requires authentication to be restored before capture.
 */
class ForegroundService : Service() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    companion object {
        private const val CHANNEL_ID        = "cognitrack_tracking"
        private const val NOTIFICATION_ID   = 1001
        const  val ACTION_START             = "com.cognitrack.START_TRACKING"
        const  val ACTION_STOP              = "com.cognitrack.STOP_TRACKING"

        fun start(context: Context) {
            if (BuildConfig.IS_DEMO || CaptureBoundary.current() == null) return
            val intent = Intent(context, ForegroundService::class.java).apply {
                action = ACTION_START
            }
            context.startForegroundService(intent)
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, ForegroundService::class.java))
        }
    }

    override fun onCreate() {
        super.onCreate()
        // Create notification channel synchronously — this is fast and required
        // before buildNotification() can succeed.
        createNotificationChannel()
        // NOTE: startForeground() is NOT called here. It is called at the top
        // of onStartCommand() so it always runs within the OS deadline regardless
        // of which code path reaches it first.
    }

    private var polling: Job? = null
    private var pollingGrant: CaptureBoundary.Grant? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val grant = CaptureBoundary.current()
        if (BuildConfig.IS_DEMO || grant == null || intent?.action == ACTION_STOP) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, buildNotification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, buildNotification())
        }
        if (pollingGrant !== grant || polling?.isActive != true) {
            polling?.cancel()
            pollingGrant = grant
            startPollingLoop(grant)
        }
        // No authenticated grant survives process death or reboot.
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        polling?.cancel()
        serviceScope.cancel()
        super.onDestroy()
    }

    // ── Native usage polling ──────────────────────────────────────────────────

    /** Poll interval in milliseconds. Default 30s; can be configured via SharedPreferences. */
    private val pollIntervalMs: Long by lazy {
        val prefs = applicationContext.getSharedPreferences("cognitrack_service_config", Context.MODE_PRIVATE)
        prefs.getLong("poll_interval_ms", 30_000L) // Default 30 seconds
    }

    private fun startPollingLoop(grant: CaptureBoundary.Grant) {
        var lastQueriedEndMs = grant.sinceMs
        polling = serviceScope.launch {
            while (isActive && CaptureBoundary.isCurrent(grant)) {
                val endMs = System.currentTimeMillis()
                if (endMs > lastQueriedEndMs) {
                    val events = queryUsageEventsNative(lastQueriedEndMs, endMs)
                    OwnedUsageBuffer.append(applicationContext, grant, events)
                    lastQueriedEndMs = endMs
                }
                delay(pollIntervalMs)
            }
        }
    }

    /**
     * Query UsageStatsManager natively and return the raw event list.
     * Only MOVE_TO_FOREGROUND / MOVE_TO_BACKGROUND events are collected.
     * Launcher and system packages are filtered out.
     */
    private fun queryUsageEventsNative(
        startMs: Long,
        endMs:   Long,
    ): List<Map<String, Any>> {
        val usm = applicationContext.getSystemService(Context.USAGE_STATS_SERVICE)
            as? UsageStatsManager ?: return emptyList()

        val usageEvents = usm.queryEvents(startMs, endMs)
        val result      = mutableListOf<Map<String, Any>>()
        val event       = UsageEvents.Event()
        val lastFgTs    = mutableMapOf<String, Long>()

        while (usageEvents.hasNextEvent()) {
            usageEvents.getNextEvent(event)
            val pkg = event.packageName ?: continue
            if (ExcludedPackages.isExcluded(pkg, packageName)) continue

            when (event.eventType) {
                UsageEvents.Event.MOVE_TO_FOREGROUND -> {
                    lastFgTs[pkg] = event.timeStamp
                    result.add(mapOf(
                        "packageName" to pkg,
                        "timestamp"   to event.timeStamp,
                        "eventType"   to "switch",
                        "durationMs"  to 0L,
                    ))
                }
                UsageEvents.Event.MOVE_TO_BACKGROUND -> {
                    val fgTs     = lastFgTs[pkg] ?: event.timeStamp
                    val duration = event.timeStamp - fgTs
                    result.add(mapOf(
                        "packageName" to pkg,
                        "timestamp"   to event.timeStamp,
                        "eventType"   to "idle",
                        "durationMs"  to duration,
                    ))
                    lastFgTs.remove(pkg)
                }
            }
        }
        return result
    }

    // ── Notification ──────────────────────────────────────────────────────────

    private fun buildNotification(): Notification {
        val pendingIntent = PendingIntent.getActivity(
            this,
            0,
            packageManager.getLaunchIntentForPackage(packageName),
            PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("CogniTrack")
            .setContentText("Monitoring focus quality")
            .setSmallIcon(R.drawable.ic_notification)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    private fun createNotificationChannel() {
        val channel = NotificationChannel(
            CHANNEL_ID,
            "CogniTrack Tracking",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Background focus quality monitoring"
        }
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(channel)
    }

}
