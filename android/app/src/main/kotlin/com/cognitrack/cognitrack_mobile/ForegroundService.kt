package com.cognitrack.cognitrack_mobile

import android.app.KeyguardManager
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
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import kotlin.math.abs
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
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(intent)
            else context.startService(intent)
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, ForegroundService::class.java))
        }
    }

    override fun onCreate() {
        super.onCreate()
        // Create notification channel synchronously — this is fast and required
        // before buildNotification() can succeed.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) createNotificationChannel()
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

    // Android 15+ limits background dataSync service time. Keep the existing
    // grant readable, but collect no further activity until foreground resume.
    override fun onTimeout(startId: Int, fgsType: Int) {
        pollingGrant?.suspended = true
        polling?.cancel()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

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
        val timeline = UsageTimeline(grant.nextQueryMs, packageName)
        var previousOffset = System.currentTimeMillis() - SystemClock.elapsedRealtime()
        polling = serviceScope.launch {
            while (isActive && CaptureBoundary.isCurrent(grant) && !grant.suspended) {
                if (!hasUsagePermission()) {
                    withContext(Dispatchers.Main) {
                        if (CaptureBoundary.isCurrent(grant)) {
                            CaptureBoundary.end(grant.token)
                            stopSelf()
                        }
                    }
                    break
                }
                val now = System.currentTimeMillis()
                val offset = now - SystemClock.elapsedRealtime()
                // Give Android a short window to publish recent transitions.
                val end = now - 2_000L
                try {
                    if (abs(offset - previousOffset) > 2_000L || end < timeline.cursor - 2_000L) {
                        timeline.skipTo(now)
                    } else if (end > timeline.cursor) {
                        val edges = queryUsageEventsNative(timeline.cursor, end)
                        ensureActive()
                        if (edges == null || !hasUsagePermission()) {
                            timeline.skipTo(end)
                        } else {
                            val usable = getSystemService(PowerManager::class.java).isInteractive &&
                                !getSystemService(KeyguardManager::class.java).isKeyguardLocked
                            val rows = timeline.advance(end, edges, usable)
                            if (CaptureBoundary.isCurrent(grant) && !grant.suspended) {
                                OwnedUsageBuffer.append(applicationContext, grant, rows)
                            }
                        }
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    // Unknown history cannot be counted as uninterrupted usage.
                    timeline.skipTo(end)
                    Log.w("CogniTrack", "Usage poll skipped: ${e.javaClass.simpleName}")
                }
                previousOffset = offset
                grant.nextQueryMs = timeline.cursor
                delay(pollIntervalMs.coerceIn(5_000L, 60_000L))
            }
        }
    }

    private fun queryUsageEventsNative(start: Long, end: Long): List<UsageEdge>? {
        val manager = getSystemService(UsageStatsManager::class.java) ?: return null
        val events = manager.queryEvents(start, end) ?: return null
        val edges = mutableListOf<UsageEdge>()
        val event = UsageEvents.Event()
        while (events.hasNextEvent()) {
            if (!events.getNextEvent(event)) return null
            // RESUMED/PAUSED share the legacy MOVE_TO_FOREGROUND/BACKGROUND
            // numeric values on pre-29 devices. Lock events may have no package.
            val kind = when (event.eventType) {
                UsageEvents.Event.ACTIVITY_RESUMED -> UsageKind.RESUME
                UsageEvents.Event.ACTIVITY_PAUSED, UsageEvents.Event.ACTIVITY_STOPPED -> UsageKind.PAUSE
                UsageEvents.Event.SCREEN_NON_INTERACTIVE -> UsageKind.SCREEN_OFF
                UsageEvents.Event.SCREEN_INTERACTIVE -> UsageKind.SCREEN_ON
                UsageEvents.Event.KEYGUARD_SHOWN -> UsageKind.LOCK
                UsageEvents.Event.KEYGUARD_HIDDEN -> UsageKind.UNLOCK
                UsageEvents.Event.DEVICE_SHUTDOWN, UsageEvents.Event.DEVICE_STARTUP -> UsageKind.RESET
                else -> continue
            }
            edges.add(UsageEdge(event.timeStamp, kind, event.packageName, event.className))
        }
        return edges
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
