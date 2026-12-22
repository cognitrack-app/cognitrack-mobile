/// Android UsageStats MethodChannel bridge.
/// Calls Kotlin UsageStatsPlugin using an authenticated capture grant.
library;

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import '../../core/cognitive_engine/models.dart';
import '../../core/account/account_session.dart';
import '../../core/cognitive_engine/app_normalizer.dart';

class UsageStatsCollector {
  static const _channel = MethodChannel('com.cognitrack/usage_stats');

  Future<void> beginAccountCapture(AccountSession session) async {
    session.requireCurrent();
    await _channel.invokeMethod('beginAccountCapture', {
      'token': session.token,
      'ownerKey': session.storageKey,
      'startedAtMs': session.startedAtMs,
    });
  }

  Future<void> endAccountCapture(String token) =>
      _channel.invokeMethod('endAccountCapture', {'token': token});

  Future<List<AppEvent>> drainAccountEvents(String token) async {
    final raw = await _channel.invokeMethod<List<dynamic>>(
      'drainAccountEvents',
      {'token': token},
    );
    return (raw ?? const []).map((item) {
      final m = Map<String, dynamic>.from(item as Map);
      final packageName = m['packageName'] as String;
      final timestamp = m['timestamp'] as int;
      final appId = normalizeAppId(packageName, Platform.android);
      return AppEvent(
        id: '${timestamp}_${packageName.hashCode}',
        timestamp: timestamp,
        appId: appId,
        category: resolveCategory(appId),
        durationMs: m['durationMs'] as int,
        eventType: EventTypeExt.fromString(m['eventType'] as String),
        deviceType: DeviceType.phone,
      );
    }).toList();
  }

  /// Request usage stats permission — deep-links to system settings.
  Future<void> requestPermission() async {
    try {
      await _channel
          .invokeMethod('requestPermission')
          .timeout(const Duration(seconds: 5));
    } on PlatformException catch (e) {
      debugPrint('[UsageStatsCollector] requestPermission error: $e');
    }
  }

  /// Check if PACKAGE_USAGE_STATS permission is granted.
  Future<bool> hasPermission() async {
    try {
      final result = await _channel
          .invokeMethod<bool>('hasPermission')
          .timeout(const Duration(seconds: 3), onTimeout: () => false);
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      debugPrint('[UsageStatsCollector] hasPermission error: $e');
      return false;
    }
  }
}
