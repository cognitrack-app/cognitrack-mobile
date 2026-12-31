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
import kotlinx.coroutines.*
import java.util.TimeZone

/** MethodChannel bridge for authenticated, permission-gated native collection. */
class UsageStatsPlugin : FlutterPlugin, MethodCallHandler {
    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private var captureToken: String? = null
    private lateinit var scope: CoroutineScope

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        channel = MethodChannel(binding.binaryMessenger, "com.cognitrack/usage_stats")
        channel.setMethodCallHandler(this)

        // Ownership is established by Dart after Firebase restores authentication.
        // Never drain the unowned legacy buffer here.
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        scope.cancel()
        if (CaptureBoundary.end(captureToken)) ForegroundService.stop(context)
        captureToken = null
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "timeZoneId" -> result.success(TimeZone.getDefault().id)
            "hasPermission" -> result.success(context.hasUsagePermission())
            "getPlatformCapabilities" -> result.success(ForegroundService.platformCapabilities(context, captureToken))
            "readLiveTransitions" -> {
                val token = call.argument<String>("token")
                result.success(if (token != null && token == captureToken)
                    ForegroundService.readLiveTransitions(context, token) else null)
            }
            "requestPermission" -> {
                val intent = Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)
                intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
                context.startActivity(intent)
                result.success(null)
            }
            "beginAccountCapture" -> {
                val token = call.argument<String>("token")
                val owner = call.argument<String>("ownerKey")
                if (BuildConfig.IS_DEMO || token == null || owner == null || !context.hasUsagePermission()) {
                    result.error("CAPTURE_DENIED", "Authenticated capture and permission required", null)
                    return
                }
                val grant = try {
                    CaptureBoundary.begin(owner, token, call.argument<Long>("startedAtMs") ?: System.currentTimeMillis())
                } catch (_: IllegalArgumentException) {
                    result.error("CAPTURE_DENIED", "Invalid capture grant", null)
                    return
                }
                captureToken = grant.token
                try {
                    ForegroundService.start(context)
                    result.success(null)
                } catch (_: Exception) {
                    if (CaptureBoundary.suspendAfterStartFailure(grant)) ForegroundService.stop(context)
                    result.error("CAPTURE_START", "Foreground capture unavailable", null)
                }
            }
            "endAccountCapture" -> {
                if (CaptureBoundary.end(call.argument<String>("token"))) ForegroundService.stop(context)
                result.success(null)
            }
            "drainAccountEvents", "ackAccountEvents" -> {
                val grant = CaptureBoundary.current(call.argument<String>("token"))
                if (grant == null || !context.hasUsagePermission()) {
                    result.error("CAPTURE_DENIED", "Capture session changed", null)
                    return
                }
                val throughId = call.argument<String>("throughId")
                scope.launch {
                    try {
                        val page = withContext(Dispatchers.IO) {
                            if (call.method == "drainAccountEvents") {
                                OwnedUsageBuffer.read(context, grant)
                            } else {
                                OwnedUsageBuffer.acknowledge(context, grant, requireNotNull(throughId))
                                null
                            }
                        }
                        if (CaptureBoundary.isCurrent(grant) && context.hasUsagePermission()) {
                            result.success(page)
                        } else {
                            result.error("CAPTURE_DENIED", "Capture session changed", null)
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        result.error("CAPTURE_DRAIN", "Usage buffer unavailable", null)
                    }
                }
            }
            else -> result.notImplemented()
        }
    }
}

@Suppress("DEPRECATION")
internal fun Context.hasUsagePermission(): Boolean = try {
    val ops = getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
    ops.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, android.os.Process.myUid(), packageName) ==
        AppOpsManager.MODE_ALLOWED
} catch (_: Exception) {
    false
}
