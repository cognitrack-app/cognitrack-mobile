/// iOS capability gate for cross-device interval timelines (Phase 5B.2D).
///
/// Apple's FamilyControls authorization and DeviceActivityReport extension
/// provide privacy-bounded aggregate summaries and coarse interval callbacks,
/// not continuous timestamp-level active/inactive intervals with monotonic
/// clock provenance. This gate keeps iOS explicitly unavailable for interval
/// metrics until a supported, entitled API is verified on a physical device.
library;

import '../../core/metrics/observation_qualification.dart';
import '../../core/metrics/evidence_contract.dart';
import 'screen_time_authorization.dart';

enum IosIntervalTimelineStatus { unavailable }

class IosTimelineCapability {
  final IosIntervalTimelineStatus status;
  final bool intervalTimelineAvailable;
  final String reason;
  final bool hasDataAccessAuthorization;
  final bool exportApiSupported;

  const IosTimelineCapability({
    required this.status,
    required this.intervalTimelineAvailable,
    required this.reason,
    required this.hasDataAccessAuthorization,
    required this.exportApiSupported,
  });

  /// Convert current Screen Time probe state into an honest timeline
  /// capability record. Always unavailable until timestamp-level monotonic
  /// ingestion and Apple's data-access entitlement are verified on hardware.
  static IosTimelineCapability evaluate(
    IOScreenTimeInfo info, {
    bool dataAccessEntitlementVerified = false,
    bool monotonicIntervalIngestionVerified = false,
  }) {
    final authorized =
        info.authorization == IOSAuthorizationState.approvedWithDataAccess;
    final String reason;
    if (info.authorization == IOSAuthorizationState.unsupported) {
      reason = 'ios-screen-time-unsupported';
    } else if (info.authorization == IOSAuthorizationState.denied) {
      reason = 'ios-screen-time-denied';
    } else if (info.authorization == IOSAuthorizationState.notDetermined) {
      reason = 'ios-screen-time-not-determined';
    } else if (info.authorization == IOSAuthorizationState.unknown) {
      reason = 'ios-screen-time-unknown';
    } else if (!info.exportSupported) {
      reason = 'ios-aggregate-only-os-unsupported';
    } else if (!authorized || !dataAccessEntitlementVerified) {
      reason = 'ios-data-access-entitlement-unverified';
    } else if (!monotonicIntervalIngestionVerified) {
      reason = 'ios-interval-ingestion-unverified';
    } else {
      // Even if future flags are set, Phase 5B.2 keeps iOS gated until the
      // physical-device collector and provenance proof land.
      reason = 'ios-interval-ingestion-unverified';
    }

    return IosTimelineCapability(
      status: IosIntervalTimelineStatus.unavailable,
      intervalTimelineAvailable: false,
      reason: reason,
      hasDataAccessAuthorization: authorized,
      exportApiSupported: info.exportSupported,
    );
  }

  /// Emit an honest unavailable observation envelope consumable by
  /// qualifyObservations() so iOS never fabricates zero or inferred activity.
  Map<String, Object?> toUnavailableObservation() => {
    'source': 'ios',
    'kind': 'unavailable',
    'evidenceQuality': 'aggregate-only',
    'clockId': null,
    'monoStartMs': null,
    'monoEndMs': null,
    'captureLatencyMs': 0,
    'samplingUncertaintyMs': 0,
    'extraRoundingMs': 0,
    'reason': reason,
  };

  /// Verify that passing this capability gate into qualifyObservations()
  /// produces status='unavailable' and a null snapshot.
  Map<String, dynamic> qualifyUnavailable({
    required Map<String, Object?> device,
    required Map<String, Object?> window,
    required int revision,
    required Map<String, Object?> policy,
  }) => qualifyObservations(
    device: device,
    window: window,
    revision: revision,
    observations: [toUnavailableObservation()],
    anchor: null,
    policy: policy,
  );

  /// The probe's existing gate is authoritative; no positive claim is added.
  Map<String, Object?> toCapabilityReport() => evaluateIosCapability(
    osExportSupported: exportApiSupported,
    authorizationStatus: switch (reason) {
      'ios-screen-time-unsupported' => 'unsupported',
      'ios-screen-time-denied' => 'denied',
      'ios-screen-time-not-determined' => 'notDetermined',
      'ios-screen-time-unknown' => 'unknown',
      _ => hasDataAccessAuthorization ? 'approvedWithDataAccess' : 'approved',
    },
    euDataAccessEntitled: reason == 'ios-interval-ingestion-unverified',
    hardwareVerified: false,
  );
}
