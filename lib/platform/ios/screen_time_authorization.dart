/// iOS Screen Time authorization bridge — Phase 3D.
///
/// Talks to `ScreenTimeAuthorization.swift` (Runner target) through the
/// "com.cognitrack/screen_time" MethodChannel. Replaces the previous
/// unconditional "iOS permissions are always granted" behaviour with an
/// honest, probe-backed state.
///
/// All native APIs referenced by the probe were verified against the iOS
/// 27.2 SDK swiftinterface:
///   - AuthorizationCenter.authorizationStatus           (iOS 15+)
///   - AuthorizationStatus.approvedWithDataAccess        (iOS 26.4+)
///   - DeviceActivityAuthorization.isAuthorized          (iOS 17+)
///   - DeviceActivityData.activityData(filteredBy:using:) (iOS 26.4+, ingestion in 3D.3)
library;

import 'package:flutter/services.dart';

/// Honest capture-availability state for iOS.
enum IOSAuthorizationState {
  /// Not iOS, or the native probe is not registered (MissingPluginException).
  unsupported,

  /// User has never been asked (iOS 15+ only).
  notDetermined,

  /// User denied — or revoked — Family Controls authorization.
  /// The FamilyControls API does not distinguish denial from revocation.
  denied,

  /// Ordinary approval (no data export on iOS < 26.4).
  approved,

  /// Approved WITH Screen Time data export (iOS 26.4+, eligible EU account).
  approvedWithDataAccess,

  /// Probe answered with an unmapped value.
  unknown,
}

/// Snapshot returned by the native probe.
class IOScreenTimeInfo {
  final IOSAuthorizationState authorization;

  /// True when the OS supports Apple's Screen Time data export API
  /// (iOS 26.4+). Export additionally requires the App/Website Usage
  /// entitlement and an eligible account — availability here is necessary,
  /// not sufficient.
  final bool exportSupported;

  /// DeviceActivity framework authorization (iOS 17+), used by the
  /// monitor-extension fallback path.
  final bool deviceActivityAuthorized;

  /// Whether Screen Time sharing is enabled for this device.
  final bool sharingEnabled;

  /// Phase 5B.2 does not support verified continuous interval ingestion.
  bool get intervalTimelineAvailable => false;
  final String intervalTimelineReason;

  const IOScreenTimeInfo({
    this.authorization = IOSAuthorizationState.unknown,
    this.exportSupported = false,
    this.deviceActivityAuthorized = false,
    this.sharingEnabled = false,
    this.intervalTimelineReason = 'aggregate-only-or-unentitled',
  });

  /// True only when Apple actually authorized Screen Time access.
  /// Manual session logging remains available regardless.
  bool get captureAvailable =>
      authorization == IOSAuthorizationState.approved ||
      authorization == IOSAuthorizationState.approvedWithDataAccess;

  static const IOScreenTimeInfo unsupported = IOScreenTimeInfo(
    authorization: IOSAuthorizationState.unsupported,
  );
}

class ScreenTimeAuthorizationBridge {
  static const MethodChannel _channel = MethodChannel(
    'com.cognitrack/screen_time',
  );

  /// Reads the current authorization state. Never throws: a missing probe
  /// (Android, simulator without the channel, old build) maps to
  /// [IOScreenTimeInfo.unsupported].
  static Future<IOScreenTimeInfo> check() async {
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>('getStatus');
      if (map == null) return IOScreenTimeInfo.unsupported;
      return infoFromMap(map);
    } on MissingPluginException {
      return IOScreenTimeInfo.unsupported;
    } on PlatformException {
      return const IOScreenTimeInfo(
        authorization: IOSAuthorizationState.unknown,
      );
    }
  }

  /// Requests Apple individual authorization (iOS 16+) and returns the
  /// refreshed state. Falls back to [check] when the probe cannot run.
  static Future<IOScreenTimeInfo> requestAuthorization() async {
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>(
        'requestAuthorization',
      );
      if (map == null) return IOScreenTimeInfo.unsupported;
      return infoFromMap(map);
    } on MissingPluginException {
      return IOScreenTimeInfo.unsupported;
    } on PlatformException {
      // authorization_failed / unsupported_os — re-read whatever state
      // the system actually holds instead of guessing.
      return check();
    }
  }

  /// Pure mapping used by both the bridge and its tests.
  static IOScreenTimeInfo infoFromMap(Map<Object?, Object?> map) {
    const statusByKey = <String, IOSAuthorizationState>{
      'notDetermined': IOSAuthorizationState.notDetermined,
      'denied': IOSAuthorizationState.denied,
      'approved': IOSAuthorizationState.approved,
      'approvedWithDataAccess': IOSAuthorizationState.approvedWithDataAccess,
    };
    final raw = map['authorizationStatus'] as String? ?? 'unknown';
    return IOScreenTimeInfo(
      authorization: statusByKey[raw] ?? IOSAuthorizationState.unknown,
      exportSupported: map['exportSupported'] == true,
      deviceActivityAuthorized: map['deviceActivityAuthorized'] == true,
      sharingEnabled: map['sharingEnabled'] == true,
      intervalTimelineReason:
          map['intervalTimelineAvailable'] == false &&
              map['intervalTimelineReason'] == 'aggregate-only-or-unentitled'
          ? 'aggregate-only-or-unentitled'
          : 'ios-interval-ingestion-unverified',
    );
  }
}
