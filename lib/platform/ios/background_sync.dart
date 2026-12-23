/// iOS background sync handler using BGAppRefresh.
/// Called from native AppDelegate via MethodChannel "com.cognitrack/sync".
///
/// Phase 3D.6: the handler now returns the honest [SyncResult.name] of the
/// attempt (or throws a PlatformException when no engine is bound), so the
/// native side can call setTaskCompleted(success:) with a real outcome
/// instead of assuming success. Apple schedules BGAppRefreshTask at its
/// discretion — foreground sync and the durable offline outbox remain the
/// primary reliability mechanisms.
library;

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import '../../core/sync/sync_engine.dart';

class IOSBackgroundSync {
  static const MethodChannel _channel = MethodChannel('com.cognitrack/sync');
  static SyncEngine? _syncEngine;

  static void initialize(SyncEngine syncEngine) {
    _syncEngine = syncEngine;
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  static void dispose() {
    _syncEngine = null;
    _channel.setMethodCallHandler(null);
  }

  static Future<Object?> _handleMethodCall(MethodCall call) async {
    if (call.method != 'triggerBackgroundSync') return null;

    final engine = _syncEngine;
    if (engine == null) {
      // Demo, signed-out, or not yet initialized: there is no live session
      // to sync. Report unavailability so native does not count it as a
      // successful sync.
      throw PlatformException(
        code: 'unavailable',
        message: 'No SyncEngine registered for background sync',
      );
    }

    final SyncResult result;
    try {
      result = await engine.syncNow();
    } catch (e, st) {
      debugPrint('[IOSBackgroundSync] Background sync failed: $e\n$st');
      throw PlatformException(
        code: 'sync_exception',
        message: '$e',
      );
    }

    if (kDebugMode) {
      debugPrint('[IOSBackgroundSync] Background sync result: ${result.name}');
    }
    // Honest outcome for the native side. synced / queuedForRetry /
    // skippedDemo map to BGTask success; unauthenticated / busy / error
    // are returned as-is and map to failure (iOS will reschedule).
    return result.name;
  }
}
