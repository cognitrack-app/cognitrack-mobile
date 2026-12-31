/// Clock synchronization foundation (Phase 5B.2A).
/// Mirrors packages/shared/src/metrics/clockProvenance.ts against the shared
/// golden corpus. Performs NO network I/O and embeds NO external time authority.
library;

import 'activity_timeline.dart';
import 'dart:math' as math;

const int utcDayMs = 86400000;
const int _maxWindowMs = 26 * 3600000;
const int _maxEpochMs = 253402300799999;
const int _maxSafeInt = 9007199254740991;
final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

enum ClockEraInvalidationReason {
  deviceRestart('device-restart'),
  clockDiscontinuity('clock-discontinuity'),
  sessionEnded('session-ended'),
  calibrationInvalid('calibration-invalid'),
  accountChanged('account-changed'),
  suspendResume('suspend-resume');

  const ClockEraInvalidationReason(this.wireName);
  final String wireName;
}

const Set<String> _verifiedProtocols = {
  'nts',
  'roughtime',
  'os-network-time',
  'attested-https',
};

const List<String> _evidenceKeys = [
  'authorityId',
  'protocol',
  'authenticated',
  'accuracyBoundVerified',
  'clockId',
  'sentMonoMs',
  'receivedMonoMs',
  'serverEpochMs',
  'serverErrorMs',
  'resolutionMs',
];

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

bool _isId(Object? value) => value is String && _idPattern.hasMatch(value);

bool _validPolicy(Map<String, Object?> policy) =>
    _readInt(policy['maxRoundTripMs'], 0, _maxWindowMs) != null &&
    _readInt(policy['maxAgeMs'], 0, _maxWindowMs) != null &&
    _readInt(policy['maxDriftPpm'], 0, 1000000) != null;

bool _hasExactKeys(Object? value, List<String> keys) {
  if (value is! Map || value.length != keys.length) return false;
  return keys.every((k) => value.containsKey(k));
}

class VerifiedTimeAnchor {
  final String authorityId;
  final String protocol;
  final Map<String, Object?> anchor;
  final int resolutionMs;
  final int extraRoundingMs;
  final int expiresAtMonoMs;

  final int maxDriftPpm;

  VerifiedTimeAnchor._({
    required this.authorityId,
    required this.protocol,
    required Map<String, Object?> anchor,
    required this.resolutionMs,
    required this.extraRoundingMs,
    required this.expiresAtMonoMs,
    required this.maxDriftPpm,
  }) : anchor = Map.unmodifiable(anchor);

  String get clockId => anchor['clockId'] as String;
  int get sentMonoMs => anchor['sentMonoMs'] as int;
  int get receivedMonoMs => anchor['receivedMonoMs'] as int;
  int get serverEpochMs => anchor['serverEpochMs'] as int;
  int get serverErrorMs => anchor['serverErrorMs'] as int;
}

class AnchorVerificationResult {
  final bool accepted;
  final VerifiedTimeAnchor? verified;
  final String? reason;

  const AnchorVerificationResult._({
    required this.accepted,
    this.verified,
    this.reason,
  });

  const AnchorVerificationResult.ok(VerifiedTimeAnchor verified)
    : this._(accepted: true, verified: verified);
  const AnchorVerificationResult.rejected(String reason)
    : this._(accepted: false, reason: reason);

  Map<String, Object?> toJson() => accepted
      ? {
          'accepted': true,
          'authorityId': verified!.authorityId,
          'protocol': verified!.protocol,
          'extraRoundingMs': verified!.extraRoundingMs,
          'expiresAtMonoMs': verified!.expiresAtMonoMs,
        }
      : {'accepted': false, 'reason': reason};
}

class CalibrationStatus {
  final String status;
  final int? remainingMs;

  const CalibrationStatus(this.status, this.remainingMs);

  Map<String, Object?> toJson() => {
    'status': status,
    'remainingMs': remainingMs,
  };
}

class UncertaintyComponents {
  final int rttHalfMs;
  final int serverErrorMs;
  final int driftMs;
  final int captureLatencyMs;
  final int roundingMs;
  final int samplingMs;
  final int? peerClockMs;
  final int totalMs;

  const UncertaintyComponents({
    required this.rttHalfMs,
    required this.serverErrorMs,
    required this.driftMs,
    required this.captureLatencyMs,
    required this.roundingMs,
    required this.samplingMs,
    this.peerClockMs,
    required this.totalMs,
  });

  Map<String, int> toJson() => {
    'rttHalfMs': rttHalfMs,
    'serverErrorMs': serverErrorMs,
    'driftMs': driftMs,
    'captureLatencyMs': captureLatencyMs,
    'roundingMs': roundingMs,
    'samplingMs': samplingMs,
    if (peerClockMs != null) 'peerClockMs': peerClockMs!,
    'totalMs': totalMs,
  };
}

class AlignedInterval {
  final int startEpochMs;
  final int endEpochMs;
  final int uncertaintyMs;
  final UncertaintyComponents components;

  const AlignedInterval({
    required this.startEpochMs,
    required this.endEpochMs,
    required this.uncertaintyMs,
    required this.components,
  });

  Map<String, Object?> toJson() => {
    'startEpochMs': startEpochMs,
    'endEpochMs': endEpochMs,
    'uncertaintyMs': uncertaintyMs,
    'components': components.toJson(),
  };
}

class UtcDayPartition {
  final int dayStartMs;
  final int dayEndMs;
  final int startMs;
  final int endMs;
  final String state;
  final bool touchesStartBoundary;
  final bool touchesEndBoundary;

  const UtcDayPartition({
    required this.dayStartMs,
    required this.dayEndMs,
    required this.startMs,
    required this.endMs,
    required this.state,
    required this.touchesStartBoundary,
    required this.touchesEndBoundary,
  });

  Map<String, Object?> toJson() => {
    'dayStartMs': dayStartMs,
    'dayEndMs': dayEndMs,
    'startMs': startMs,
    'endMs': endMs,
    'state': state,
    'touchesStartBoundary': touchesStartBoundary,
    'touchesEndBoundary': touchesEndBoundary,
  };
}

/// Verify an incoming time-authority sample before it can anchor a clock era.
/// Compares against monotonic bounds only so a skewed local wall clock can
/// still be aligned honestly.
AnchorVerificationResult verifyTimeAuthorityEvidence(
  Object? evidence,
  String activeClockId,
  Map<String, Object?> policy,
) {
  if (!_hasExactKeys(evidence, _evidenceKeys)) {
    return const AnchorVerificationResult.rejected('invalid-evidence-shape');
  }
  if (!_validPolicy(policy)) {
    return const AnchorVerificationResult.rejected('invalid-policy');
  }
  final map = Map<String, Object?>.from(evidence as Map);
  final authorityId = map['authorityId'];
  if (!_isId(authorityId)) {
    return const AnchorVerificationResult.rejected('invalid-authority-id');
  }
  final protocol = map['protocol'];
  if (protocol is! String || !_verifiedProtocols.contains(protocol)) {
    return const AnchorVerificationResult.rejected('protocol-unverified');
  }
  if (map['authenticated'] != true) {
    return const AnchorVerificationResult.rejected(
      'authority-not-authenticated',
    );
  }
  if (map['accuracyBoundVerified'] != true) {
    return const AnchorVerificationResult.rejected('accuracy-bound-unverified');
  }
  final clockId = map['clockId'];
  if (!_isId(clockId) || !_isId(activeClockId) || clockId != activeClockId) {
    return const AnchorVerificationResult.rejected('clock-era-mismatch');
  }
  final sent = _readInt(map['sentMonoMs'], 0, _maxSafeInt);
  final received = sent == null
      ? null
      : _readInt(map['receivedMonoMs'], sent, _maxSafeInt);
  if (sent == null || received == null) {
    return const AnchorVerificationResult.rejected('invalid-monotonic-bracket');
  }
  final serverEpoch = _readInt(map['serverEpochMs'], 0, _maxEpochMs);
  if (serverEpoch == null) {
    return const AnchorVerificationResult.rejected('invalid-server-epoch');
  }
  final serverError = _readInt(map['serverErrorMs'], 0, _maxWindowMs);
  if (serverError == null) {
    return const AnchorVerificationResult.rejected('unknown-server-error');
  }
  final resolution = _readInt(map['resolutionMs'], 0, _maxWindowMs);
  if (resolution == null) {
    return const AnchorVerificationResult.rejected('invalid-resolution');
  }
  final maxRtt = _readInt(policy['maxRoundTripMs'], 0, _maxWindowMs)!;
  final maxAge = _readInt(policy['maxAgeMs'], 0, _maxWindowMs)!;
  if (received - sent > maxRtt) {
    return const AnchorVerificationResult.rejected('round-trip-exceeded');
  }
  if (received > _maxSafeInt - maxAge) {
    return const AnchorVerificationResult.rejected('expiry-overflow');
  }

  final anchor = <String, Object?>{
    'clockId': clockId,
    'sentMonoMs': sent,
    'receivedMonoMs': received,
    'serverEpochMs': serverEpoch,
    'serverErrorMs': serverError,
  };
  final base = alignMonotonicTimestamp(anchor, activeClockId, received, policy);
  if (base == null) {
    return const AnchorVerificationResult.rejected('alignment-rejected');
  }
  final extraRoundingMs = resolution > 1 ? resolution - 1 : 0;
  final totalAtAnchor = base['uncertaintyMs']! + extraRoundingMs;
  if (totalAtAnchor < 0 || totalAtAnchor > _maxWindowMs) {
    return const AnchorVerificationResult.rejected('uncertainty-exceeded');
  }

  return AnchorVerificationResult.ok(
    VerifiedTimeAnchor._(
      authorityId: authorityId as String,
      protocol: protocol,
      anchor: anchor,
      resolutionMs: resolution,
      extraRoundingMs: extraRoundingMs,
      expiresAtMonoMs: received + maxAge,
      maxDriftPpm: _readInt(policy['maxDriftPpm'], 0, 1000000)!,
    ),
  );
}

CalibrationStatus evaluateCalibrationStatus(
  VerifiedTimeAnchor? verified,
  String activeClockId,
  int atMonoMs,
  Map<String, Object?> policy, {
  double recalibrateAtFraction = 0.75,
}) {
  if (verified == null ||
      !_validPolicy(policy) ||
      !_isId(activeClockId) ||
      verified.clockId != activeClockId ||
      _readInt(atMonoMs, verified.receivedMonoMs, _maxSafeInt) == null ||
      !recalibrateAtFraction.isFinite ||
      recalibrateAtFraction < 0 ||
      recalibrateAtFraction > 1) {
    return const CalibrationStatus('invalid-era', null);
  }
  final maxAge = math.min(
    _readInt(policy['maxAgeMs'], 0, _maxWindowMs)!,
    verified.expiresAtMonoMs - verified.receivedMonoMs,
  );
  final elapsed = atMonoMs - verified.receivedMonoMs;
  if (elapsed > maxAge) {
    return const CalibrationStatus('expired', 0);
  }
  final remaining = maxAge - elapsed;
  final recalibrateAfter = (maxAge * recalibrateAtFraction).floor();
  return CalibrationStatus(
    elapsed >= recalibrateAfter ? 'recalibrate-soon' : 'valid',
    remaining,
  );
}

AlignedInterval? alignMonotonicInterval(
  VerifiedTimeAnchor verified,
  String activeClockId,
  int monoStartMs,
  int monoEndMs,
  Map<String, Object?> policy,
  int captureLatencyMs,
  int samplingMs,
) {
  if (!_validPolicy(policy) ||
      _readInt(monoStartMs, 0, _maxSafeInt) == null ||
      _readInt(monoEndMs, monoStartMs + 1, _maxSafeInt) == null ||
      _readInt(captureLatencyMs, 0, _maxWindowMs) == null ||
      _readInt(samplingMs, 0, _maxWindowMs) == null ||
      _readInt(verified.extraRoundingMs, 0, _maxWindowMs) == null) {
    return null;
  }
  if (monoEndMs > verified.expiresAtMonoMs) return null;
  final driftPpm = math.max(
    _readInt(policy['maxDriftPpm'], 0, 1000000)!,
    verified.maxDriftPpm,
  );
  final effectivePolicy = {...policy, 'maxDriftPpm': driftPpm};
  final startAligned = alignMonotonicTimestamp(
    verified.anchor,
    activeClockId,
    monoStartMs,
    effectivePolicy,
  );
  final endAligned = alignMonotonicTimestamp(
    verified.anchor,
    activeClockId,
    monoEndMs,
    effectivePolicy,
  );
  if (startAligned == null ||
      endAligned == null ||
      endAligned['epochMs']! <= startAligned['epochMs']!) {
    return null;
  }
  final rtt = verified.receivedMonoMs - verified.sentMonoMs;
  final rttHalfMs = (rtt / 2).ceil();
  final serverErrorMs = verified.serverErrorMs;
  final driftMs = ((monoEndMs - verified.sentMonoMs + 1) * driftPpm / 1000000)
      .ceil();
  final roundingMs = 1 + verified.extraRoundingMs;
  final totalMs =
      endAligned['uncertaintyMs']! +
      verified.extraRoundingMs +
      captureLatencyMs +
      samplingMs;
  if (totalMs < 0 ||
      totalMs > _maxWindowMs ||
      rttHalfMs +
              serverErrorMs +
              driftMs +
              captureLatencyMs +
              roundingMs +
              samplingMs !=
          totalMs) {
    return null;
  }
  return AlignedInterval(
    startEpochMs: startAligned['epochMs']!,
    endEpochMs: endAligned['epochMs']!,
    uncertaintyMs: totalMs,
    components: UncertaintyComponents(
      rttHalfMs: rttHalfMs,
      serverErrorMs: serverErrorMs,
      driftMs: driftMs,
      captureLatencyMs: captureLatencyMs,
      roundingMs: roundingMs,
      samplingMs: samplingMs,
      totalMs: totalMs,
    ),
  );
}

List<UtcDayPartition> partitionSpanByUtcDay(
  int startMs,
  int endMs,
  String state,
  int clockUncertaintyMs,
) {
  if (_readInt(startMs, 0, _maxEpochMs) == null ||
      _readInt(endMs, startMs + 1, _maxEpochMs) == null ||
      endMs - startMs > _maxWindowMs ||
      (state != 'active' && state != 'inactive') ||
      _readInt(clockUncertaintyMs, 0, _maxWindowMs) == null) {
    throw const FormatException('Invalid UTC day partition input');
  }
  final parts = <UtcDayPartition>[];
  var dayStart = (startMs ~/ utcDayMs) * utcDayMs;
  while (dayStart < endMs) {
    final dayEnd = dayStart + utcDayMs;
    if (dayEnd > _maxEpochMs) {
      throw const FormatException('UTC day partition exceeds maximum epoch');
    }
    final partStart = startMs > dayStart ? startMs : dayStart;
    final partEnd = endMs < dayEnd ? endMs : dayEnd;
    parts.add(
      UtcDayPartition(
        dayStartMs: dayStart,
        dayEndMs: dayEnd,
        startMs: partStart,
        endMs: partEnd,
        state: state,
        touchesStartBoundary: partStart - clockUncertaintyMs < dayStart,
        touchesEndBoundary: partEnd + clockUncertaintyMs > dayEnd,
      ),
    );
    dayStart = dayEnd;
  }
  return parts;
}

class ClockEraTracker {
  String? _clockId;
  final _usedClockIds = <String>{};
  String? _accountScope;
  String? _sessionToken;
  int? _startedMonoMs;
  int? _lastMonoMs;
  int? _lastWallMs;
  VerifiedTimeAnchor? _verifiedAnchor;
  ClockEraInvalidationReason? _invalidationReason;

  bool get active => _clockId != null;
  String? get currentClockId => _clockId;
  int? get lastObservedMonoMs => _lastMonoMs;
  VerifiedTimeAnchor? get currentAnchor => _verifiedAnchor;
  ClockEraInvalidationReason? get invalidationReason => _invalidationReason;

  void beginEra({
    required String clockId,
    required int monoMs,
    required int wallMs,
    required String accountScope,
    required String sessionToken,
  }) {
    if (!_isId(clockId) ||
        _usedClockIds.contains(clockId) ||
        _readInt(monoMs, 0, _maxSafeInt) == null ||
        _readInt(wallMs, 0, _maxEpochMs) == null ||
        accountScope.isEmpty ||
        sessionToken.isEmpty) {
      throw const FormatException('Invalid clock era initialization');
    }
    _usedClockIds.add(clockId);
    _clockId = clockId;
    _accountScope = accountScope;
    _sessionToken = sessionToken;
    _startedMonoMs = monoMs;
    _lastMonoMs = monoMs;
    _lastWallMs = wallMs;
    _verifiedAnchor = null;
    _invalidationReason = null;
  }

  void invalidate(ClockEraInvalidationReason reason) {
    _clockId = null;
    _accountScope = null;
    _sessionToken = null;
    _startedMonoMs = null;
    _lastMonoMs = null;
    _lastWallMs = null;
    _verifiedAnchor = null;
    _invalidationReason = reason;
  }

  void invalidateCalibration() =>
      invalidate(ClockEraInvalidationReason.calibrationInvalid);

  ClockEraInvalidationReason? observeSample({
    required int monoMs,
    required int wallMs,
    required int maxWallJumpMs,
    required String accountScope,
    required String sessionToken,
  }) {
    final lastMono = _lastMonoMs;
    final lastWall = _lastWallMs;
    if (_clockId == null || lastMono == null || lastWall == null) {
      return _invalidationReason ?? ClockEraInvalidationReason.sessionEnded;
    }
    if (accountScope != _accountScope) {
      invalidate(ClockEraInvalidationReason.accountChanged);
      return ClockEraInvalidationReason.accountChanged;
    }
    if (sessionToken != _sessionToken) {
      invalidate(ClockEraInvalidationReason.sessionEnded);
      return ClockEraInvalidationReason.sessionEnded;
    }
    if (_readInt(monoMs, lastMono, _maxSafeInt) == null ||
        _readInt(wallMs, 0, _maxEpochMs) == null ||
        _readInt(maxWallJumpMs, 0, _maxWindowMs) == null) {
      invalidate(ClockEraInvalidationReason.clockDiscontinuity);
      return ClockEraInvalidationReason.clockDiscontinuity;
    }
    final monoDelta = monoMs - lastMono;
    final wallDelta = wallMs - lastWall;
    if ((wallDelta - monoDelta).abs() > maxWallJumpMs) {
      invalidate(ClockEraInvalidationReason.clockDiscontinuity);
      return ClockEraInvalidationReason.clockDiscontinuity;
    }
    _lastMonoMs = monoMs;
    _lastWallMs = wallMs;
    return null;
  }

  AnchorVerificationResult installAnchor(
    Object? evidence,
    Map<String, Object?> policy,
  ) {
    final id = _clockId;
    final started = _startedMonoMs;
    if (id == null || started == null) {
      return const AnchorVerificationResult.rejected('era-inactive');
    }
    final result = verifyTimeAuthorityEvidence(evidence, id, policy);
    if (!result.accepted) return result;
    if (result.verified!.sentMonoMs < started) {
      return const AnchorVerificationResult.rejected('anchor-predates-era');
    }
    if (_verifiedAnchor != null &&
        result.verified!.receivedMonoMs <= _verifiedAnchor!.receivedMonoMs) {
      return const AnchorVerificationResult.rejected('stale-anchor-response');
    }
    _verifiedAnchor = result.verified;
    return result;
  }

  CalibrationStatus calibrationStatus(
    int atMonoMs,
    Map<String, Object?> policy, {
    double recalibrateAtFraction = 0.75,
  }) {
    final id = _clockId;
    if (id == null) return const CalibrationStatus('invalid-era', null);
    return evaluateCalibrationStatus(
      _verifiedAnchor,
      id,
      atMonoMs,
      policy,
      recalibrateAtFraction: recalibrateAtFraction,
    );
  }

  AlignedInterval? alignInterval(
    int monoStartMs,
    int monoEndMs,
    Map<String, Object?> policy,
    int captureLatencyMs,
    int samplingMs,
  ) {
    final id = _clockId;
    final anchor = _verifiedAnchor;
    if (id == null || anchor == null) return null;
    return alignMonotonicInterval(
      anchor,
      id,
      monoStartMs,
      monoEndMs,
      policy,
      captureLatencyMs,
      samplingMs,
    );
  }
}
