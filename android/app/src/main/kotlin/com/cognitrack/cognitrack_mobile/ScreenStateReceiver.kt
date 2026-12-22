package com.cognitrack.cognitrack_mobile

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import io.flutter.embedding.engine.plugins.FlutterPlugin

/** Records unlocks as raw pickup events belonging to the active capture grant. */
class ScreenStateReceiver : FlutterPlugin, BroadcastReceiver() {
    private lateinit var context: Context

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext

        // Register broadcast receiver
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_USER_PRESENT)
        }
        context.registerReceiver(this, filter)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context.unregisterReceiver(this)
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_USER_PRESENT -> {
                val grant = CaptureBoundary.current() ?: return
                val timestamp = System.currentTimeMillis()
                OwnedUsageBuffer.append(context, grant, listOf(mapOf("packageName" to "cognitrack_pickup", "timestamp" to timestamp, "eventType" to "pickup", "durationMs" to 0L)))
            }
            Intent.ACTION_SCREEN_ON -> {
                // Do nothing here — AOD triggers this without a real pickup
            }
        }
    }

}
