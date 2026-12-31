/// Platform-agnostic observation validation and qualification (Phase 5B.2E).
/// Mirrors packages/shared/src/metrics/observationQualification.ts against
/// the shared golden corpus. Never fabricates intervals or clock alignment.
library;

import 'activity_timeline.dart';
import 'clock_provenance.dart';
import 'peer_clock.dart';

const int _maxWindowMs = 26 * 3600000;
const int _maxEpochMs = 253402300799999;
const int _maxSafeInt = 9007199254740991;
const int _maxObservations = 50000;
final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
const Set<String> _reasons = {
  'unknown-gap',
  'unavailable',
  'no-evidence',
  'device-restart',
  'clock-discontinuity',
  'session-ended',
  'calibration-invalid',
  'account-changed',
  'suspend-resume',
  'permission-lost',
  'era-inactive',
  'pre-era-wall-only',
  'invalid-query-window',
  'wall-clock-jump',
  'late-event-rejected',
  'excluded-package',
  'state-mismatch-at-poll-end',
  'lock-screen',
  'suspend',
  'tracker-stopped',
  'account-retired',
  'suspended',
  'locked',
  'invalid-clock-sample',
  'poll-latency-exceeded',
  'locked-or-unknown-idle',
  'missing-foreground-observation',
  'baseline-sample',
  'sample-gap',
  'idle-to-active-unattributed',
  'ios-screen-time-unsupported',
  'ios-screen-time-denied',
  'ios-screen-time-not-determined',
  'ios-screen-time-unknown',
  'ios-aggregate-only-os-unsupported',
  'ios-data-access-entitlement-unverified',
  'ios-interval-ingestion-unverified',
  'aggregate-only-or-unentitled',
  'poll-era-mismatch',
  'contradictory-idle-state',
  'query-gap',
  'query-overlap-replay-required',
  'wall-mapping-unverified',
  'query-event-out-of-range',
  'poll-evidence-unverified',
  'duplicate-query',
  'android-timing-unverified',
  'screen-interactive',
  'interactive-not-user-activity',
  'live-state-blocked',
  'live-state-mismatch',
  'ambiguous-event-order',
  'replay-window-exceeded',
  'late-event-outside-overlap',
  'boot-count-changed',
  'timezone-changed',
  'service-interrupted',
  'service-timeout',
  'wall-clock-changed',
};

const List<String> _obsKeys = [
  'source',
  'kind',
  'evidenceQuality',
  'clockId',
  'monoStartMs',
  'monoEndMs',
  'captureLatencyMs',
  'samplingUncertaintyMs',
  'extraRoundingMs',
  'reason',
];

const Set<String> _sources = {'macos', 'windows', 'android', 'ios'};
const Set<String> _kinds = {
  'foreground-active',
  'confirmed-inactive',
  'device-state-interactive',
  'unavailable',
  'unknown-gap',
};
const Set<String> _qualities = {
  'monotonic-bracketed',
  'monotonic-mapped',
  'wall-only',
  'aggregate-only',
  'none',
};

Never _invalid(String message) =>
    throw FormatException('Invalid activity observation: $message');

int? _readInt(Object? value, int min, int max) {
  if (value is! num ||
      !value.isFinite ||
      value < min ||
      value > max ||
      value != value.truncate()) {
    return null;
  }
  return value.toInt();
}

Map<String, Object?> _exactObject(Object? value, List<String> keys) {
  if (value is! Map ||
      value.length != keys.length ||
      keys.any((k) => !value.containsKey(k))) {
    return _invalid('unexpected or missing fields');
  }
  return Map<String, Object?>.from(value);
}

class _Obs {
  final String source;
  final String kind;
  final String evidenceQuality;
  final String? clockId;
  final int? monoStartMs;
  final int? monoEndMs;
  final int captureLatencyMs;
  final int samplingUncertaintyMs;
  final int extraRoundingMs;
  final String? reason;

  const _Obs({
    required this.source,
    required this.kind,
    required this.evidenceQuality,
    required this.clockId,
    required this.monoStartMs,
    required this.monoEndMs,
    required this.captureLatencyMs,
    required this.samplingUncertaintyMs,
    required this.extraRoundingMs,
    required this.reason,
  });
}

_Obs _parseObservation(Object? value, String deviceType) {
  final x = _exactObject(value, _obsKeys);
  final source = x['source'];
  if (source is! String || !_sources.contains(source)) {
    return _invalid('source');
  }
  final expectedType = (source == 'android' || source == 'ios')
      ? 'phone'
      : 'desktop';
  if (expectedType != deviceType) {
    return _invalid('source does not match device class');
  }
  final kind = x['kind'];
  if (kind is! String || !_kinds.contains(kind)) return _invalid('kind');
  final quality = x['evidenceQuality'];
  if (quality is! String || !_qualities.contains(quality)) {
    return _invalid('evidenceQuality');
  }
  final clockId = x['clockId'];
  if (clockId != null &&
      (clockId is! String || !_idPattern.hasMatch(clockId))) {
    return _invalid('clockId');
  }
  final monoStart = x['monoStartMs'] == null
      ? null
      : _readInt(x['monoStartMs'], 0, _maxSafeInt);
  if (x['monoStartMs'] != null && monoStart == null) {
    return _invalid('monoStartMs');
  }
  final monoEnd = x['monoEndMs'] == null
      ? null
      : _readInt(x['monoEndMs'], 0, _maxSafeInt);
  if (x['monoEndMs'] != null && monoEnd == null) {
    return _invalid('monoEndMs');
  }
  if (monoStart != null && monoEnd != null && monoEnd < monoStart) {
    return _invalid('reversed monotonic bracket');
  }
  final captureLatency = _readInt(x['captureLatencyMs'], 0, _maxWindowMs);
  final sampling = _readInt(x['samplingUncertaintyMs'], 0, _maxWindowMs);
  final extraRounding = _readInt(x['extraRoundingMs'], 0, _maxWindowMs);
  if (captureLatency == null || sampling == null || extraRounding == null) {
    return _invalid('uncertainty bound');
  }
  final reason = x['reason'];
  if (reason != null && (reason is! String || !_reasons.contains(reason))) {
    return _invalid('reason');
  }
  return _Obs(
    source: source,
    kind: kind,
    evidenceQuality: quality,
    clockId: clockId as String?,
    monoStartMs: monoStart,
    monoEndMs: monoEnd,
    captureLatencyMs: captureLatency,
    samplingUncertaintyMs: sampling,
    extraRoundingMs: extraRounding,
    reason: reason as String?,
  );
}

class _SpanEntry {
  final int startMs;
  final int endMs;
  final String state;
  const _SpanEntry(this.startMs, this.endMs, this.state);
}

Map<String, dynamic> qualifyObservations({
  required Object? device,
  required Object? window,
  required Object? revision,
  required Object? observations,
  required VerifiedTimeAnchor? anchor,
  PeerClockSession? peerClock,
  required Map<String, Object?> policy,
}) {
  final dev = _exactObject(device, ['deviceId', 'deviceType']);
  final deviceId = dev['deviceId'];
  final deviceType = dev['deviceType'];
  if (deviceId is! String ||
      !_idPattern.hasMatch(deviceId) ||
      (deviceType != 'phone' && deviceType != 'desktop')) {
    return _invalid('device identity');
  }
  final win = _exactObject(window, ['startMs', 'endMs']);
  final winStart = _readInt(win['startMs'], 0, _maxEpochMs);
  final winEnd = _readInt(win['endMs'], 0, _maxEpochMs);
  if (winStart == null ||
      winEnd == null ||
      winEnd <= winStart ||
      winEnd - winStart > _maxWindowMs) {
    return _invalid('window');
  }
  final rev = _readInt(revision, 1, _maxSafeInt);
  if (rev == null) return _invalid('revision');
  if (observations is! List || observations.length > _maxObservations) {
    return _invalid('observations limit');
  }

  final reasons = <String>{};
  var acceptedObservationCount = 0;
  var unknownObservationCount = 0;
  var unalignedEncountered = false;
  var boundaryClipped = false;
  int? maxUncertaintyMs;
  UncertaintyComponents? worstCaseUncertainty;
  final rawSpans = <_SpanEntry>[];

  for (final item in observations) {
    final obs = _parseObservation(item, deviceType as String);
    if (obs.source == 'ios') {
      unknownObservationCount++;
      reasons.add('ios-aggregate-only-unavailable');
      continue;
    }
    if (obs.kind == 'device-state-interactive') {
      unknownObservationCount++;
      reasons.add('interactive-not-user-activity');
      continue;
    }
    if (obs.source == 'android' && obs.evidenceQuality == 'monotonic-mapped') {
      unknownObservationCount++;
      unalignedEncountered = true;
      reasons.add('android-timing-unverified');
      continue;
    }
    if (obs.kind == 'unknown-gap' || obs.kind == 'unavailable') {
      unknownObservationCount++;
      reasons.add(obs.reason ?? obs.kind);
      continue;
    }
    if (obs.evidenceQuality == 'wall-only') {
      unknownObservationCount++;
      unalignedEncountered = true;
      reasons.add('wall-only-unaligned');
      continue;
    }
    if (obs.evidenceQuality == 'aggregate-only') {
      unknownObservationCount++;
      reasons.add('aggregate-only-unavailable');
      continue;
    }
    if (obs.evidenceQuality == 'none') {
      unknownObservationCount++;
      reasons.add(obs.reason ?? 'no-evidence');
      continue;
    }
    // The remaining active/inactive intervals require affirmative evidence.
    // Diagnostic reasons describe a gap, invalid state or missing evidence.
    if (obs.reason != null) {
      unknownObservationCount++;
      reasons.add(obs.reason!);
      continue;
    }
    if (obs.clockId == null ||
        obs.monoStartMs == null ||
        obs.monoEndMs == null ||
        obs.monoEndMs! <= obs.monoStartMs!) {
      unknownObservationCount++;
      reasons.add('missing-monotonic-bracket');
      continue;
    }

    if (anchor == null) {
      unknownObservationCount++;
      unalignedEncountered = true;
      reasons.add('no-verified-time-anchor');
      continue;
    }
    if (peerClock == null && obs.clockId != anchor.clockId) {
      unknownObservationCount++;
      unalignedEncountered = true;
      reasons.add('clock-era-mismatch');
      continue;
    }
    if (peerClock == null && obs.monoStartMs! < anchor.receivedMonoMs) {
      unknownObservationCount++;
      unalignedEncountered = true;
      reasons.add('observation-predates-anchor');
      continue;
    }

    final aligned = peerClock != null
        ? peerClock.align(
            deviceId: deviceId,
            peerClockId: obs.clockId!,
            start: obs.monoStartMs!,
            end: obs.monoEndMs!,
            anchor: anchor,
            policy: policy,
            captureMs: obs.captureLatencyMs,
            samplingMs: obs.samplingUncertaintyMs,
            roundingMs: obs.extraRoundingMs,
          )
        : alignMonotonicInterval(
            anchor,
            anchor.clockId,
            obs.monoStartMs!,
            obs.monoEndMs!,
            policy,
            obs.captureLatencyMs,
            obs.samplingUncertaintyMs,
          );
    if (aligned == null) {
      unknownObservationCount++;
      unalignedEncountered = true;
      reasons.add(
        peerClock != null
            ? 'peer-clock-unaligned'
            : 'anchor-expired-or-out-of-range',
      );
      continue;
    }

    final totalUncertainty = aligned.uncertaintyMs + obs.extraRoundingMs;
    if (totalUncertainty < 0 || totalUncertainty > _maxWindowMs) {
      unknownObservationCount++;
      unalignedEncountered = true;
      reasons.add('uncertainty-out-of-bounds');
      continue;
    }

    if (aligned.endEpochMs + totalUncertainty <= winStart ||
        aligned.startEpochMs - totalUncertainty >= winEnd) {
      reasons.add('outside-window');
      continue;
    }
    final startMs = aligned.startEpochMs;
    final endMs = aligned.endEpochMs;
    if (aligned.startEpochMs < winStart ||
        aligned.endEpochMs > winEnd ||
        startMs - totalUncertainty < winStart ||
        endMs + totalUncertainty > winEnd) {
      boundaryClipped = true;
    }

    final components = UncertaintyComponents(
      rttHalfMs: aligned.components.rttHalfMs,
      serverErrorMs: aligned.components.serverErrorMs,
      driftMs: aligned.components.driftMs,
      captureLatencyMs: aligned.components.captureLatencyMs,
      roundingMs: aligned.components.roundingMs + obs.extraRoundingMs,
      samplingMs: aligned.components.samplingMs,
      peerClockMs: aligned.components.peerClockMs,
      totalMs: totalUncertainty,
    );
    rawSpans.add(
      _SpanEntry(
        startMs,
        endMs,
        obs.kind == 'foreground-active' ? 'active' : 'inactive',
      ),
    );
    acceptedObservationCount++;
    if (maxUncertaintyMs == null || totalUncertainty > maxUncertaintyMs) {
      maxUncertaintyMs = totalUncertainty;
      worstCaseUncertainty = components;
    }
  }

  rawSpans.sort((a, b) {
    final c = a.startMs.compareTo(b.startMs);
    return c != 0 ? c : a.endMs.compareTo(b.endMs);
  });

  // Preserve independent brackets, including uncertainty-only window evidence.
  var activeEnd = -1, inactiveEnd = -1;
  for (final span in rawSpans) {
    if (span.startMs < (span.state == 'active' ? inactiveEnd : activeEnd)) {
      reasons.add('contradictory-spans');
      return {
        'status': 'unavailable',
        'snapshot': null,
        'diagnostics': {
          'acceptedObservationCount': 0,
          'unknownObservationCount':
              unknownObservationCount + acceptedObservationCount,
          'rejectedReasons': reasons.toList()..sort(),
          'boundaryClipped': boundaryClipped,
          'maxUncertaintyMs': null,
          'worstCaseUncertainty': null,
        },
      };
    }
    if (span.state == 'active' && span.endMs > activeEnd) {
      activeEnd = span.endMs;
    }
    if (span.state == 'inactive' && span.endMs > inactiveEnd) {
      inactiveEnd = span.endMs;
    }
  }

  final sortedReasons = reasons.toList()..sort();
  if (rawSpans.isEmpty || maxUncertaintyMs == null) {
    return {
      'status': unalignedEncountered ? 'unaligned' : 'unavailable',
      'snapshot': null,
      'diagnostics': {
        'acceptedObservationCount': 0,
        'unknownObservationCount': unknownObservationCount,
        'rejectedReasons': sortedReasons,
        'boundaryClipped': boundaryClipped,
        'maxUncertaintyMs': null,
        'worstCaseUncertainty': null,
      },
    };
  }

  final snapshot = applyActivitySnapshot(null, {
    'version': 2,
    'deviceId': deviceId,
    'deviceType': deviceType,
    'window': {'startMs': winStart, 'endMs': winEnd},
    'revision': rev,
    'clockUncertaintyMs': maxUncertaintyMs,
    'spans': rawSpans
        .map((s) => {'startMs': s.startMs, 'endMs': s.endMs, 'state': s.state})
        .toList(),
  });

  return {
    'status': 'qualified',
    'snapshot': snapshot,
    'diagnostics': {
      'acceptedObservationCount': acceptedObservationCount,
      'unknownObservationCount': unknownObservationCount,
      'rejectedReasons': sortedReasons,
      'boundaryClipped': boundaryClipped,
      'maxUncertaintyMs': maxUncertaintyMs,
      'worstCaseUncertainty': worstCaseUncertainty!.toJson(),
    },
  };
}
