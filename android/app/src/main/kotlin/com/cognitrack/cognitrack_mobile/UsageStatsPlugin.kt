package com.cognitrack.cognitrack_mobile

import android.content.Context
import android.content.Intent
import android.provider.Settings
import android.app.AppOpsManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result

/** MethodChannel bridge for authenticated, permission-gated native collection. */
class UsageStatsPlugin : FlutterPlugin, MethodCallHandler {
    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private var captureToken: String? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "com.cognitrack/usage_stats")
        channel.setMethodCallHandler(this)

        // Ownership is established by Dart after Firebase restores authentication.
        // Never drain the unowned legacy buffer here.
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        if (CaptureBoundary.end(captureToken)) ForegroundService.stop(context)
        captureToken = null
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "hasPermission" -> result.success(hasUsagePermission())
            "requestPermission" -> {
                val intent = Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)
                intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
                context.startActivity(intent)
                result.success(null)
            }
            "beginAccountCapture" -> {
                val token = call.argument<String>("token")
                val owner = call.argument<String>("ownerKey")
                if (BuildConfig.IS_DEMO || token == null || owner == null || !hasUsagePermission()) {
                    result.error("CAPTURE_DENIED", "Authenticated capture and permission required", null)
                    return
                }
                try {
                    CaptureBoundary.begin(owner, token, call.argument<Long>("startedAtMs") ?: System.currentTimeMillis())
                    ForegroundService.start(context)
                    captureToken = token
                    result.success(null)
                } catch (e: Exception) {
                    if (CaptureBoundary.end(token)) ForegroundService.stop(context)
                    result.error("CAPTURE_START", e.message, null)
                }
            }
            "endAccountCapture" -> {
                if (CaptureBoundary.end(call.argument<String>("token"))) ForegroundService.stop(context)
                result.success(null)
            }
            "drainAccountEvents" -> {
                val grant = CaptureBoundary.current(call.argument<String>("token"))
                if (grant == null) {
                    result.error("CAPTURE_DENIED", "Capture session changed", null)
                } else {
                    try { result.success(OwnedUsageBuffer.drain(context, grant)) }
                    catch (e: Exception) { result.error("CAPTURE_DRAIN", e.message, null) }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun hasUsagePermission(): Boolean {
        return try {
            val appOps = context.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
            val mode = appOps.checkOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS,
                android.os.Process.myUid(),
                context.packageName
            )
            mode == AppOpsManager.MODE_ALLOWED
        } catch (e: Exception) {
            false
        }
    }

}
