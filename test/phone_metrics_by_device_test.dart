/// Phase 3D.5 (mobile side) — device-scoped phone metrics writes.
///
/// The session write map must carry BOTH the legacy `phoneMetrics` mirror
/// (backward compatibility with existing readers) and the authoritative
/// device-scoped `phoneMetricsByDevice.{installationId}` entry, so two
/// phones on one account stop overwriting each other.
library;

import 'package:cognitrack_mobile/core/cognitive_engine/models.dart';
import 'package:cognitrack_mobile/core/sync/firestore_client.dart';
import 'package:flutter_test/flutter_test.dart';

// 64-char hex-style device id (production device IDs are SHA-256 hex).
const String kDeviceA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

PhoneSyncPayload makePayload({String deviceId = kDeviceA}) => PhoneSyncPayload(
      date: '2026-12-23',
      deviceId: deviceId,
      platform: 'ios',
      cognitiveDebt: 10,
      cognitiveLoadPct: 20,
      wmCapacityRemaining: 90,
      residueAtEOD: 0.1,
      totalScreenTime: 2,
      totalSwitches: 5,
      totalPickups: 2,
      switchVelocityPeak: 1.5,
      categoryBreakdown: const CategoryBreakdown(
        productive: 40,
        tools: 30,
        entertainment: 10,
        social: 10,
        passiveWaste: 10,
      ),
      peakLoadHour: 10,
      hourlyLoad: List.filled(24, 0),
      lastUpdated: '2026-12-23T10:00:00Z',
      timezone: 'Europe/Copenhagen',
      schemaVersion: 2,
    );

void main() {
  test('write map contains legacy mirror and device-scoped entry', () {
    final deviceId = 'b'.padRight(64, '1');
    final payload = makePayload(deviceId: deviceId);

    final map = buildPhoneMetricsWrite('uid-123', payload);

    expect(map['userId'], 'uid-123');
    expect(map['date'], '2026-12-23');

    final legacy = map['phoneMetrics'] as Map<String, dynamic>;
    final byDevice = map['phoneMetricsByDevice'] as Map<String, dynamic>;

    expect(byDevice.keys, [deviceId]);
    // Legacy mirror and device entry carry identical content.
    expect(legacy, byDevice[deviceId]);
    expect(legacy['deviceId'], deviceId);
    expect(legacy['agentType'], 'phone');
    expect(legacy['schemaVersion'], 2);
    expect(legacy['timezone'], 'Europe/Copenhagen');
    expect((legacy['hourlyLoad'] as List), hasLength(24));
  });

  test('second device writes its own key without touching the first', () {
    final payloadA = makePayload(deviceId: 'a' * 64);
    final payloadB = makePayload(deviceId: 'c' * 63 + '2');

    // Each write is a merge into its own key — simulate both writes.
    final writeA = buildPhoneMetricsWrite('uid', payloadA);
    final writeB = buildPhoneMetricsWrite('uid', payloadB);

    final byDeviceA = writeA['phoneMetricsByDevice'] as Map<String, dynamic>;
    final byDeviceB = writeB['phoneMetricsByDevice'] as Map<String, dynamic>;

    expect(byDeviceA.keys, [kDeviceA]);
    expect(byDeviceB.keys, ['c' * 63 + '2']);
    expect(byDeviceA.keys, isNot(containsAll(byDeviceB.keys)));
  });

  test('unsafe Firestore key characters are sanitised', () {
    final payload = makePayload(deviceId: 'test.device/1[x]');
    final map = buildPhoneMetricsWrite('uid', payload);
    final byDevice = map['phoneMetricsByDevice'] as Map<String, dynamic>;

    expect(byDevice.keys, ['test_device_1_x_']);
    // The payload itself keeps the original deviceId for ownership checks.
    expect((byDevice.values.single as Map)['deviceId'], 'test.device/1[x]');
  });

  test('device entry round-trips through PhoneSyncPayload.fromFirestore',
      () {
    final payload = makePayload();
    final map = buildPhoneMetricsWrite('uid', payload);
    final byDevice = map['phoneMetricsByDevice'] as Map<String, dynamic>;

    final decoded = PhoneSyncPayload.fromFirestore(
      Map<String, dynamic>.from(byDevice.values.single as Map),
    );

    expect(decoded.deviceId, payload.deviceId);
    expect(decoded.date, payload.date);
    expect(decoded.timezone, payload.timezone);
    expect(decoded.totalSwitches, payload.totalSwitches);
    expect(decoded.cognitiveLoadPct, payload.cognitiveLoadPct);
    expect(decoded.schemaVersion, payload.schemaVersion);
  });
}
