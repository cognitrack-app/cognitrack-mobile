package com.cognitrack.cognitrack_mobile

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.IntentFilter
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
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

        @Volatile private var activeService: ForegroundService? = null

        private fun captureEnabled(context: Context) =
            context.getSharedPreferences("cognitrack_service_config", Context.MODE_PRIVATE)
                .getBoolean("fgs_capture_enabled", true)

        /** Read-only runtime health, never inferred from permission/config alone. */
        fun platformCapabilities(context: Context, token: String?): Map<String, Any> {
            val service = activeService
            val health = service?.health
            val grant = token?.let { CaptureBoundary.current(it) }
            val permitted = context.hasUsagePermission()
            val enabled = captureEnabled(context)
            val running = !BuildConfig.IS_DEMO && permitted && enabled && grant != null &&
                !grant.suspended && service != null && health != null && health.grant === grant && service.polling?.isActive == true &&
                SystemClock.elapsedRealtime() - health.atElapsedMs in 0..service.healthTtlMs
            return androidCapabilityReport(BuildConfig.IS_DEMO, permitted, enabled,
                running, running && health?.preview == true)
        }

        fun readLiveTransitions(context: Context, token: String?): Map<String, Any>? {
            val service = activeService ?: return null
            val grant = CaptureBoundary.current(token) ?: return null
            val window = service.transitions ?: return null
            val health = service.health
            if (BuildConfig.IS_DEMO || service.pollingGrant !== grant || service.polling?.isActive != true ||
                !captureEnabled(context) || !context.hasUsagePermission() || health?.grant !== grant ||
                SystemClock.elapsedRealtime() - health.atElapsedMs !in 0..service.healthTtlMs) {
                window.clear()
                return null
            }
            return window.read(grant)
        }

        fun start(context: Context) {
            check(!BuildConfig.IS_DEMO && CaptureBoundary.current() != null)
            check(captureEnabled(context)) { "Foreground capture disabled; no deferred history collector" }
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

    @Volatile private var polling: Job? = null
    @Volatile private var pollingGrant: CaptureBoundary.Grant? = null
    private data class Health(val grant: CaptureBoundary.Grant, val atElapsedMs: Long, val preview: Boolean)
    @Volatile private var health: Health? = null
    private val healthTtlMs get() = pollIntervalMs.coerceIn(5_000L, 60_000L) * 2 + 5_000
    // Received clock-change callbacks invalidate preview; absence is not proof of continuity.
    private val timeGeneration = java.util.concurrent.atomic.AtomicLong()
    private var receiver: BroadcastReceiver? = null
    private var transitions: LiveTransitionWindow? = null

    private fun retireReceiver() {
        transitions?.clear()
        transitions = null
        receiver?.let { unregisterReceiver(it) }
        receiver = null
    }

    /** One receiver per service run. An already queued delivery cannot write
     * to a replacement window, even on a restart with the same account. */
    private fun registerTransitions(grant: CaptureBoundary.Grant): LiveTransitionWindow? {
        val window = LiveTransitionWindow(grant, SystemClock::elapsedRealtimeNanos)
        val listener = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (transitions !== window) return
                if (intent.action == Intent.ACTION_TIME_CHANGED || intent.action == Intent.ACTION_TIMEZONE_CHANGED) {
                    timeGeneration.incrementAndGet()
                    window.clear()
                    return
                }
                if (!CaptureBoundary.isCurrent(grant) || grant.suspended || polling?.isActive != true ||
                    !context.hasUsagePermission() || !captureEnabled(context)) {
                    window.clear()
                    return
                }
                val signal = when (intent.action) {
                    Intent.ACTION_SCREEN_ON -> LiveTransitionWindow.Signal.SCREEN_ON
                    Intent.ACTION_SCREEN_OFF -> LiveTransitionWindow.Signal.SCREEN_OFF
                    Intent.ACTION_USER_PRESENT -> LiveTransitionWindow.Signal.USER_PRESENT
                    else -> return
                }
                window.record(signal)
            }
        }
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_TIME_CHANGED)
            addAction(Intent.ACTION_TIMEZONE_CHANGED)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_USER_PRESENT)
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(listener, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("DEPRECATION")
                registerReceiver(listener, filter)
            }
        } catch (_: Exception) {
            // Diagnostics must never prevent the existing usage poll from starting.
            return null
        }
        receiver = listener
        transitions = window
        return window
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val grant = CaptureBoundary.current()
        if (BuildConfig.IS_DEMO || grant == null || grant.suspended || !captureEnabled(this) || !hasUsagePermission() || intent?.action == ACTION_STOP) {
            retireReceiver()
            health = null
            polling?.cancel()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                startForeground(NOTIFICATION_ID, buildNotification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            } else {
                startForeground(NOTIFICATION_ID, buildNotification())
            }
        } catch (e: Exception) {
            CaptureBoundary.suspendAfterStartFailure(grant)
            retireReceiver()
            health = null
            polling?.cancel()
            stopSelf()
            Log.w("CogniTrack", "Foreground start failed: ${e.javaClass.simpleName}")
            return START_NOT_STICKY
        }
        activeService = this
        if (pollingGrant !== grant || polling?.isActive != true) {
            retireReceiver()
            health = null
            polling?.cancel()
            pollingGrant = grant
            startPollingLoop(grant)
        }
        // No authenticated grant survives process death or reboot.
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // A platform timeout retires runtime health and suspends the grant.
    override fun onTimeout(startId: Int, fgsType: Int) {
        retireReceiver()
        health = null
        pollingGrant?.takeIf { CaptureBoundary.isCurrent(it) }?.suspended = true
        polling?.cancel()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        health = null
        if (activeService === this) activeService = null
        retireReceiver()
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
        val previewEnabled = applicationContext.getSharedPreferences("cognitrack_service_config", Context.MODE_PRIVATE)
            .getBoolean("fgs_provenance_preview_enabled", false)
        // Optional diagnostic computation only. Failure must not stop legacy capture.
        val window = registerTransitions(grant)
        val preview = if (previewEnabled && window != null) {
            try { AndroidDualSourceCaptureEngine(packageName) }
            catch (_: Exception) { null }
        } else null
        polling = serviceScope.launch(start = CoroutineStart.LAZY) {
            val job = currentCoroutineContext()[Job]
            var previewGeneration = timeGeneration.get()
            while (isActive && CaptureBoundary.isCurrent(grant) && !grant.suspended) {
                if (!captureEnabled(applicationContext)) {
                    health = null
                    withContext(Dispatchers.Main) {
                        if (CaptureBoundary.isCurrent(grant)) {
                            grant.suspended = true
                            stopSelf()
                        }
                    }
                    break
                }
                if (!hasUsagePermission()) {
                    withContext(Dispatchers.Main) {
                        if (CaptureBoundary.isCurrent(grant)) {
                            CaptureBoundary.end(grant.token)
                            stopSelf()
                        }
                    }
                    break
                }
                val pollGeneration = window?.generation
                val now = System.currentTimeMillis()
                val offset = now - SystemClock.elapsedRealtime()
                // Give Android a short window to publish recent transitions.
                val end = now - 2_000L
                var switches = 0
                var legacyHealthy = false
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
                            val rows = timeline.advance(end, edges, usable, wakeEvidenceThroughMs = now)
                            ensureActive()
                            if (CaptureBoundary.isCurrent(grant) && !grant.suspended && polling === job) {
                                OwnedUsageBuffer.append(applicationContext, grant, rows)
                                legacyHealthy = true
                                if (window != null) switches = rows.count { it["eventType"] == "switch" }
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
                ensureActive()
                if (!CaptureBoundary.isCurrent(grant) || grant.suspended || polling !== job) break
                grant.nextQueryMs = timeline.cursor
                if (window != null && pollGeneration != null) {
                    window.finishPoll(pollGeneration, legacyHealthy, switches)
                }
                var previewHealthy = false
                if (preview != null && CaptureBoundary.isCurrent(grant) && !grant.suspended) {
                    try {
                        val generation = timeGeneration.get()
                        if (generation != previewGeneration) {
                            preview.invalidate(grant.token, AndroidEraInvalidation.WALL_CLOCK_CHANGED)
                        }
                        previewGeneration = generation
                        previewHealthy = pollPreview(preview, grant, generation)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        preview.invalidate(grant.token, AndroidEraInvalidation.SERVICE_INTERRUPTED)
                    }
                }
                ensureActive()
                if (CaptureBoundary.isCurrent(grant) && !grant.suspended && pollingGrant === grant && polling === job) {
                    health = if (legacyHealthy) Health(grant, SystemClock.elapsedRealtime(), previewHealthy) else null
                }
                delay(pollIntervalMs.coerceIn(5_000L, 60_000L))
            }
        }
        polling?.start()
    }

    private fun clockSample(): ClockSample {
        val before = SystemClock.elapsedRealtimeNanos()
        val wall = System.currentTimeMillis()
        return ClockSample(wall, before, SystemClock.elapsedRealtimeNanos())
    }

    private fun bootCount(): Int? =
        Settings.Global.getInt(contentResolver, Settings.Global.BOOT_COUNT, -1).takeIf { it >= 0 }

    private fun pollPreview(engine: AndroidDualSourceCaptureEngine, grant: CaptureBoundary.Grant, generation: Long): Boolean {
        val start = clockSample()
        val boot = bootCount()
        val queryStart = engine.queryStartWallMs
        if (queryStart == null) {
            engine.beginEra(java.util.UUID.randomUUID().toString(), grant.token, start, boot)
            return false
        }
        val queryEnd = start.wallMs - 2_000L
        if (queryEnd <= queryStart) return false
        if (queryEnd - queryStart > 300_000L) {
            engine.invalidate(grant.token, AndroidEraInvalidation.SESSION_ENDED)
            return false
        }
        val edges = queryUsageEventsNative(queryStart, queryEnd, maxEdges = 4096)
        val stateBefore = SystemClock.elapsedRealtimeNanos()
        val stateWall = System.currentTimeMillis()
        val interactive = getSystemService(PowerManager::class.java).isInteractive
        val locked = getSystemService(KeyguardManager::class.java).isKeyguardLocked
        val end = ClockSample(stateWall, stateBefore, SystemClock.elapsedRealtimeNanos())
        if (!CaptureBoundary.isCurrent(grant) || grant.suspended || generation != timeGeneration.get() || boot != bootCount()) {
            engine.invalidate(grant.token, AndroidEraInvalidation.SERVICE_INTERRUPTED)
            return false
        }
        val revision = engine.poll(grant.token, start, end, boot, queryStart, queryEnd, edges,
            hasUsagePermission(), interactive, locked) ?: return false
        // Explicitly diagnostic only: no timeline journal, upload, buffer or
        // drain/ack consumer before a retention + durable replay contract exists.
        val receipt = engine.sampleDeviceState(grant.token, end)
        return !revision.invalidated && receipt != null
    }

    private fun queryUsageEventsNative(start: Long, end: Long, maxEdges: Int = Int.MAX_VALUE): List<UsageEdge>? {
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
            if (edges.size >= maxEdges) return null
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
