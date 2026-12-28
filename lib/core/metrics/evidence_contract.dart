/// Cross-platform capture capability and evidence contract (Phase 5B.3A).
/// Mirrors packages/shared/src/metrics/evidenceContract.ts against the shared
/// golden corpus. Zero network I/O, zero PII.
library;

const List<String> _reportKeys = [
  'platform',
  'captureMode',
  'backgroundExecution',
  'clockSource',
  'measurementTier',
  'supportsLiveTransitions',
  'supportsIntervalTimeline',
  'supportsOverlapBounds',
  'requiresEntitlementReview',
  'playPolicyReviewRequired',
  'reasons',
];

const Set<String> _platforms = {'macos', 'windows', 'android', 'ios'};
const Set<String> _captureModes = {
  'event-driven-live',
  'dual-source-monotonic',
  'legacy-wall-polling',
  'polling-bracketed',
  'deferred-history',
  'aggregate-only',
  'manual-only',
  'unavailable',
};
const Set<String> _bgModes = {
  'continuous-agent',
  'fgs-special-use',
  'fgs-data-sync-limited',
  'deferred-workmanager',
  'os-sandboxed',
  'none',
};
const Set<String> _clockSources = {
  'mach-absolute-time',
  'query-performance-counter',
  'elapsed-realtime-nanos',
  'elapsed-realtime-ms',
  'wall-clock-only',
  'none',
};
const Set<String> _tiers = {'qualified', 'estimated', 'unknown', 'unavailable'};
const Set<String> _reasons = {
  'usage-permission-missing',
  'fgs-not-running',
  'fgs-capture-disabled-no-backfill',
  'fgs-special-use-play-review-required',
  'android-boot-fgs-restricted',
  'android-fgs-datasynclimit-noncompliant',
  'android-capture-timing-unverified',
  'ios-screen-time-unsupported',
  'ios-screen-time-denied',
  'ios-screen-time-not-determined',
  'ios-screen-time-unknown',
  'ios-aggregate-only-os-unsupported',
  'ios-eu-entitlement-required',
  'ios-hardware-verification-pending',
  'ios-aggregate-overlap-pending',
  'desktop-permission-missing',
  'desktop-provenance-unverified',
  'demo-capture-disabled',
};
const int _maxReasons = 16;

Never _invalid(String message) =>
    throw FormatException('Invalid platform capability report: $message');

/// Strict decoder enforcing honesty invariants across all platforms.
Map<String, Object?> parsePlatformCapability(Object? value) {
  if (value is! Map ||
      value.length != _reportKeys.length ||
      _reportKeys.any((k) => !value.containsKey(k))) {
    return _invalid('unexpected or missing fields');
  }
  final obj = Map<String, Object?>.from(value);
  final platform = obj['platform'];
  final captureMode = obj['captureMode'];
  final backgroundExecution = obj['backgroundExecution'];
  final clockSource = obj['clockSource'];
  final measurementTier = obj['measurementTier'];
  if (platform is! String || !_platforms.contains(platform)) {
    return _invalid('platform');
  }
  if (captureMode is! String || !_captureModes.contains(captureMode)) {
    return _invalid('captureMode');
  }
  if (backgroundExecution is! String ||
      !_bgModes.contains(backgroundExecution)) {
    return _invalid('backgroundExecution');
  }
  if (clockSource is! String || !_clockSources.contains(clockSource)) {
    return _invalid('clockSource');
  }
  if (measurementTier is! String || !_tiers.contains(measurementTier)) {
    return _invalid('measurementTier');
  }
  for (final flag in const [
    'supportsLiveTransitions',
    'supportsIntervalTimeline',
    'supportsOverlapBounds',
    'requiresEntitlementReview',
    'playPolicyReviewRequired',
  ]) {
    if (obj[flag] is! bool) return _invalid(flag);
  }
  final rawReasons = obj['reasons'];
  if (rawReasons is! List ||
      rawReasons.isEmpty ||
      rawReasons.length > _maxReasons) {
    return _invalid('reasons');
  }
  final seen = <String>{};
  final reasons = <String>[];
  for (final r in rawReasons) {
    if (r is! String || !_reasons.contains(r)) {
      return _invalid('reason token');
    }
    if (!seen.add(r)) return _invalid('duplicate reason');
    reasons.add(r);
  }

  final live = obj['supportsLiveTransitions'] as bool;
  final timeline = obj['supportsIntervalTimeline'] as bool;
  final overlap = obj['supportsOverlapBounds'] as bool;

  final entitlement = obj['requiresEntitlementReview'] as bool;
  final play = obj['playPolicyReviewRequired'] as bool;
  if (live || timeline || overlap || measurementTier == 'qualified') {
    return _invalid('interval capabilities remain gated');
  }
  final mode = captureMode;
  final bg = backgroundExecution;
  final clock = clockSource;
  final tier = measurementTier;
  bool valid;
  if (platform == 'android') {
    valid =
        !entitlement &&
        ((mode == 'unavailable' &&
                tier == 'unavailable' &&
                clock == 'none' &&
                (bg == 'none' || (bg == 'fgs-data-sync-limited' && play))) ||
            (bg == 'fgs-special-use' &&
                tier == 'estimated' &&
                play &&
                ((mode == 'legacy-wall-polling' &&
                        clock == 'wall-clock-only') ||
                    (mode == 'dual-source-monotonic' &&
                        (clock == 'elapsed-realtime-nanos' ||
                            clock == 'elapsed-realtime-ms')))));
  } else if (platform == 'ios') {
    valid =
        !play &&
        bg == 'os-sandboxed' &&
        tier == 'unavailable' &&
        (((mode == 'unavailable' || mode == 'manual-only') &&
                clock == 'none') ||
            (mode == 'aggregate-only' &&
                (clock == 'none' || clock == 'wall-clock-only')));
  } else {
    valid =
        !play &&
        !entitlement &&
        bg == 'continuous-agent' &&
        clock ==
            (platform == 'macos'
                ? 'mach-absolute-time'
                : 'query-performance-counter') &&
        ((mode == 'unavailable' && tier == 'unavailable') ||
            ((mode == 'event-driven-live' || mode == 'polling-bracketed') &&
                tier == 'unknown'));
  }
  if (!valid) return _invalid('inconsistent platform capabilities');
  bool exactly(List<String> expected) =>
      reasons.length == expected.length && expected.every(seen.contains);
  if (platform == 'android') {
    valid = mode != 'unavailable'
        ? exactly([
            'android-capture-timing-unverified',
            'fgs-special-use-play-review-required',
          ])
        : bg == 'fgs-data-sync-limited'
        ? exactly(['android-fgs-datasynclimit-noncompliant']) ||
              exactly([
                'android-fgs-datasynclimit-noncompliant',
                'android-boot-fgs-restricted',
              ])
        : play
        ? exactly(['fgs-not-running', 'fgs-special-use-play-review-required'])
        : exactly(['demo-capture-disabled']) ||
              exactly(['usage-permission-missing']) ||
              exactly(['fgs-capture-disabled-no-backfill']);
  } else if (platform == 'ios') {
    valid = mode == 'unavailable'
        ? (!entitlement && exactly(['ios-screen-time-unsupported'])) ||
              (entitlement && exactly(['ios-screen-time-unknown']))
        : mode == 'manual-only'
        ? (!entitlement && exactly(['ios-screen-time-denied'])) ||
              (entitlement && exactly(['ios-screen-time-not-determined']))
        : clock == 'none'
        ? (!entitlement && exactly(['ios-aggregate-only-os-unsupported'])) ||
              (entitlement && exactly(['ios-eu-entitlement-required']))
        : (entitlement && exactly(['ios-hardware-verification-pending'])) ||
              (!entitlement && exactly(['ios-aggregate-overlap-pending']));
  } else {
    valid = exactly([
      mode == 'unavailable'
          ? 'desktop-permission-missing'
          : 'desktop-provenance-unverified',
    ]);
  }
  if (!valid) return _invalid('inconsistent capability reasons');

  return {
    'platform': platform,
    'captureMode': captureMode,
    'backgroundExecution': backgroundExecution,
    'clockSource': clockSource,
    'measurementTier': measurementTier,
    'supportsLiveTransitions': live,
    'supportsIntervalTimeline': timeline,
    'supportsOverlapBounds': overlap,
    'requiresEntitlementReview': obj['requiresEntitlementReview'] as bool,
    'playPolicyReviewRequired': obj['playPolicyReviewRequired'] as bool,
    'reasons': reasons,
  };
}

Map<String, Object?> evaluateAndroidCapability({
  required int targetSdk,
  required bool hasUsagePermission,
  required String fgsMode,
  required bool hasElapsedRealtimeNanos,
  bool captureRunning = false,
  bool monotonicPreviewRunning = false,
}) {
  if (targetSdk < 21) {
    throw const FormatException('Invalid Android targetSdk');
  }
  if (!hasUsagePermission) {
    return parsePlatformCapability({
      'platform': 'android',
      'captureMode': 'unavailable',
      'backgroundExecution': 'none',
      'clockSource': 'none',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': false,
      'playPolicyReviewRequired': false,
      'reasons': ['usage-permission-missing'],
    });
  }
  if (fgsMode == 'data-sync') {
    final reasons = <String>['android-fgs-datasynclimit-noncompliant'];
    if (targetSdk >= 35) reasons.add('android-boot-fgs-restricted');
    reasons.sort();
    return parsePlatformCapability({
      'platform': 'android',
      'captureMode': 'unavailable',
      'backgroundExecution': 'fgs-data-sync-limited',
      'clockSource': 'none',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': false,
      'playPolicyReviewRequired': true,
      'reasons': reasons,
    });
  }
  if (fgsMode == 'deferred-only') {
    return parsePlatformCapability({
      'platform': 'android',
      'captureMode': 'unavailable',
      'backgroundExecution': 'none',
      'clockSource': 'none',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': false,
      'playPolicyReviewRequired': false,
      'reasons': ['fgs-capture-disabled-no-backfill'],
    });
  }
  if (fgsMode != 'special-use') {
    throw const FormatException('Invalid Android fgsMode');
  }
  final preview = captureRunning && monotonicPreviewRunning;
  return parsePlatformCapability({
    'platform': 'android',
    'captureMode': !captureRunning
        ? 'unavailable'
        : preview
        ? 'dual-source-monotonic'
        : 'legacy-wall-polling',
    'backgroundExecution': captureRunning ? 'fgs-special-use' : 'none',
    'clockSource': !captureRunning
        ? 'none'
        : !preview
        ? 'wall-clock-only'
        : hasElapsedRealtimeNanos
        ? 'elapsed-realtime-nanos'
        : 'elapsed-realtime-ms',
    'measurementTier': captureRunning ? 'estimated' : 'unavailable',
    'supportsLiveTransitions': false,
    'supportsIntervalTimeline': false,
    'supportsOverlapBounds': false,
    'requiresEntitlementReview': false,
    'playPolicyReviewRequired': true,
    'reasons': [
      captureRunning ? 'android-capture-timing-unverified' : 'fgs-not-running',
      'fgs-special-use-play-review-required',
    ],
  });
}

Map<String, Object?> evaluateIosCapability({
  required bool osExportSupported,
  required String authorizationStatus,
  required bool euDataAccessEntitled,
  required bool hardwareVerified,
}) {
  if (authorizationStatus == 'unsupported') {
    return parsePlatformCapability({
      'platform': 'ios',
      'captureMode': 'unavailable',
      'backgroundExecution': 'os-sandboxed',
      'clockSource': 'none',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': false,
      'playPolicyReviewRequired': false,
      'reasons': ['ios-screen-time-unsupported'],
    });
  }
  if (authorizationStatus == 'denied') {
    return parsePlatformCapability({
      'platform': 'ios',
      'captureMode': 'manual-only',
      'backgroundExecution': 'os-sandboxed',
      'clockSource': 'none',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': false,
      'playPolicyReviewRequired': false,
      'reasons': ['ios-screen-time-denied'],
    });
  }
  if (authorizationStatus == 'notDetermined') {
    return parsePlatformCapability({
      'platform': 'ios',
      'captureMode': 'manual-only',
      'backgroundExecution': 'os-sandboxed',
      'clockSource': 'none',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': true,
      'playPolicyReviewRequired': false,
      'reasons': ['ios-screen-time-not-determined'],
    });
  }
  if (authorizationStatus == 'unknown') {
    return parsePlatformCapability({
      'platform': 'ios',
      'captureMode': 'unavailable',
      'backgroundExecution': 'os-sandboxed',
      'clockSource': 'none',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': true,
      'playPolicyReviewRequired': false,
      'reasons': ['ios-screen-time-unknown'],
    });
  }
  if (!osExportSupported) {
    return parsePlatformCapability({
      'platform': 'ios',
      'captureMode': 'aggregate-only',
      'backgroundExecution': 'os-sandboxed',
      'clockSource': 'none',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': false,
      'playPolicyReviewRequired': false,
      'reasons': ['ios-aggregate-only-os-unsupported'],
    });
  }
  if (authorizationStatus != 'approvedWithDataAccess' ||
      !euDataAccessEntitled) {
    return parsePlatformCapability({
      'platform': 'ios',
      'captureMode': 'aggregate-only',
      'backgroundExecution': 'os-sandboxed',
      'clockSource': 'none',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': true,
      'playPolicyReviewRequired': false,
      'reasons': ['ios-eu-entitlement-required'],
    });
  }
  if (!hardwareVerified) {
    return parsePlatformCapability({
      'platform': 'ios',
      'captureMode': 'aggregate-only',
      'backgroundExecution': 'os-sandboxed',
      'clockSource': 'wall-clock-only',
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': true,
      'playPolicyReviewRequired': false,
      'reasons': ['ios-hardware-verification-pending'],
    });
  }
  return parsePlatformCapability({
    'platform': 'ios',
    'captureMode': 'aggregate-only',
    'backgroundExecution': 'os-sandboxed',
    'clockSource': 'wall-clock-only',
    'measurementTier': 'unavailable',
    'supportsLiveTransitions': false,
    'supportsIntervalTimeline': false,
    'supportsOverlapBounds': false,
    'requiresEntitlementReview': false,
    'playPolicyReviewRequired': false,
    'reasons': ['ios-aggregate-overlap-pending'],
  });
}

Map<String, Object?> evaluateDesktopCapability({
  required String platform,
  required bool hasPermission,
  required bool eventDrivenActive,
}) {
  if (platform != 'macos' && platform != 'windows') {
    throw const FormatException('Invalid desktop platform');
  }
  final clockSource = platform == 'macos'
      ? 'mach-absolute-time'
      : 'query-performance-counter';
  if (!hasPermission) {
    return parsePlatformCapability({
      'platform': platform,
      'captureMode': 'unavailable',
      'backgroundExecution': 'continuous-agent',
      'clockSource': clockSource,
      'measurementTier': 'unavailable',
      'supportsLiveTransitions': false,
      'supportsIntervalTimeline': false,
      'supportsOverlapBounds': false,
      'requiresEntitlementReview': false,
      'playPolicyReviewRequired': false,
      'reasons': ['desktop-permission-missing'],
    });
  }
  return parsePlatformCapability({
    'platform': platform,
    'captureMode': eventDrivenActive
        ? 'event-driven-live'
        : 'polling-bracketed',
    'backgroundExecution': 'continuous-agent',
    'clockSource': clockSource,
    'measurementTier': 'unknown',
    'supportsLiveTransitions': false,
    'supportsIntervalTimeline': false,
    'supportsOverlapBounds': false,
    'requiresEntitlementReview': false,
    'playPolicyReviewRequired': false,
    'reasons': ['desktop-provenance-unverified'],
  });
}
