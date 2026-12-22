package com.cognitrack.cognitrack_mobile

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Demo never registers usage/pickup collection or schedules sync.
        if (BuildConfig.IS_DEMO) return

        // Register all native plugins
        flutterEngine.plugins.add(UsageStatsPlugin())
        flutterEngine.plugins.add(ScreenStateReceiver())

        // Initialize WorkManager for periodic sync when app is in background
        WorkManagerScheduler.schedule(applicationContext)

        // MethodChannel for sync trigger coordination between Worker and Dart
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cognitrack/sync_trigger")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasPendingSyncTrigger" -> result.success(SyncTriggerStore.hasSyncTrigger(applicationContext))
                    "drainSyncTrigger" -> {
                        SyncTriggerStore.drainSyncTrigger(applicationContext)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
