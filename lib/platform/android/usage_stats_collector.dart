/// Android UsageStats MethodChannel bridge.
/// Calls Kotlin UsageStatsPlugin using an authenticated capture grant.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import '../../core/cognitive_engine/models.dart';
import '../../core/account/account_session.dart';
import '../../core/metrics/evidence_contract.dart';
import '../../core/metrics/live_transitions.dart';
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

  Future<void> acknowledgeAccountEvents(String token, String throughId) =>
      _channel.invokeMethod('ackAccountEvents', {
        'token': token,
        'throughId': throughId,
      });

  static Future<String> timeZoneId() async {
    final zone = await _channel.invokeMethod<String>('timeZoneId');
    if (zone == null || zone.trim().isEmpty) {
      throw StateError('Android time zone unavailable');
    }
    return zone;
  }

  /// The native buffer retains this ordered prefix until SQLite commits it.
  Future<List<AppEvent>> drainAccountEvents(String token) async {
    final raw = await _channel.invokeMethod<List<dynamic>>(
      'drainAccountEvents',
      {'token': token},
    );
    return (raw ?? const []).map((item) {
      final m = Map<String, dynamic>.from(item as Map);
      final packageName = m['packageName'] as String;
      final timestamp = m['timestamp'] as int;
      final eventId = m['eventId'] as String;
      final duration = m['durationMs'] as int;
      final kind = m['eventType'] as String;
      if (eventId.isEmpty ||
          packageName.isEmpty ||
          timestamp < 0 ||
          !const {'switch', 'active', 'pickup', 'break'}.contains(kind) ||
          (kind == 'active' || kind == 'break'
              ? duration <= 0
              : duration != 0)) {
        throw const FormatException('Invalid native usage event');
      }
      final appId = normalizeAppId(packageName, Platform.android);
      return AppEvent(
        id: eventId,
        timestamp: timestamp,
        appId: appId,
        category: resolveCategory(appId),
        durationMs: duration,
        eventType: EventTypeExt.fromString(kind),
        deviceType: DeviceType.phone,
      );
    }).toList();
  }

  /// Non-destructive read. This preview never enters the scalar drain queue.
  Future<Map<String, Object?>?> readLiveTransitions(
    AccountSession session,
  ) async {
    if (!session.isCurrent) return null;
    try {
      final raw = await _channel
          .invokeMethod<Object?>('readLiveTransitions', {
            'token': session.token,
          })
          .timeout(const Duration(seconds: 3));
      if (!session.isCurrent || raw == null) return null;
      final page = parseLiveTransitions(raw);
      return page['source'] == 'android' ? page : null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on TimeoutException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// Read runtime health; malformed, missing or timed-out replies are unknown.
  Future<Map<String, Object?>?> getPlatformCapabilities() async {
    try {
      final raw = await _channel
          .invokeMethod<Object?>('getPlatformCapabilities')
          .timeout(const Duration(seconds: 3));
      final report = parsePlatformCapability(raw);
      return report['platform'] == 'android' ? report : null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on TimeoutException {
      return null;
    } on FormatException {
      return null;
    }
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
