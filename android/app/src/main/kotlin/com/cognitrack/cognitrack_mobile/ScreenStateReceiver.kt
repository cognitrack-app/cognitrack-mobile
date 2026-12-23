package com.cognitrack.cognitrack_mobile

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import io.flutter.embedding.engine.plugins.FlutterPlugin
import kotlinx.coroutines.*
import android.util.Log

/** Records unlocks as raw pickup events belonging to the active capture grant. */
class ScreenStateReceiver : FlutterPlugin, BroadcastReceiver() {
    private lateinit var context: Context
    private val worker = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext

        // Register broadcast receiver
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_USER_PRESENT)
        }
        context.registerReceiver(this, filter)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context.unregisterReceiver(this)
        worker.cancel()
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_USER_PRESENT) return
        val grant = CaptureBoundary.current() ?: return
        if (grant.suspended || !context.hasUsagePermission()) return
        val timestamp = System.currentTimeMillis()
        val pending = goAsync()
        worker.launch {
            try {
                if (!grant.suspended && context.hasUsagePermission()) {
                    OwnedUsageBuffer.append(context, grant, listOf(mapOf(
                        "packageName" to "cognitrack_pickup", "timestamp" to timestamp,
                        "eventType" to "pickup", "durationMs" to 0L,
                    )))
                }
            } catch (e: Exception) {
                Log.w("CogniTrack", "Pickup not recorded: ${e.javaClass.simpleName}")
            }
        }.invokeOnCompletion { pending.finish() }
    }
}
