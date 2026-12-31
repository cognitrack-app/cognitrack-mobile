/// Relative time conversion only. No UTC anchor, enrollment or network I/O.
library;

import 'dart:math' as math;
import 'clock_provenance.dart';

const _maxTick = 281474976710655; // 2^48 - 1, exact in both runtimes.
const _maxAge = 26 * 3600000;
const _maxSamples = 8;
final _id = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
const _requestKeys = {
  'version',
  'sessionId',
  'fromClockId',
  'toClockId',
  'sequence',
};
const _replyKeys = {..._requestKeys, 'receivedMonoMs', 'sentMonoMs'};

int? _integer(Object? value, [int min = 0, int max = _maxTick]) {
  if (value is! num ||
      !value.isFinite ||
      value < min ||
      value > max ||
      value != value.truncate()) {
    return null;
  }
  return value.toInt();
}

typedef PeerLocalSample = ({
  int monoMs,
  int wallMs,
  String accountScope,
  String sessionToken,
});
typedef _Exchange = ({int t1, int t2, int t3, int t4});

/// The uncertainty is for clock conversion only. Capture and sampling errors
/// must be included separately before using measurements.
typedef RelativeInterval = ({
  String clockId,
  int startMonoMs,
  int endMonoMs,
  int uncertaintyMs,
});

class PeerClockPolicy {
  final int maxRoundTripMs;
  final int maxAgeMs;

  /// Rate error of local ticks per peer tick, including BOTH clocks.
  final int maxRelativeDriftPpm;

  /// Combined local + peer timestamp error in local ms, including rounding.
  final int timestampErrorMs;
  final int maxUncertaintyMs;
  final int maxWallJumpMs;

  PeerClockPolicy({
    required this.maxRoundTripMs,
    required this.maxAgeMs,
    required this.maxRelativeDriftPpm,
    required this.timestampErrorMs,
    required this.maxUncertaintyMs,
    required this.maxWallJumpMs,
  }) {
    if (_integer(maxRoundTripMs, 1, 60000) == null ||
        _integer(maxAgeMs, maxRoundTripMs, _maxAge) == null ||
        _integer(maxRelativeDriftPpm, 0, 100000) == null ||
        _integer(timestampErrorMs, 2, 60000) == null ||
        _integer(maxUncertaintyMs, 0, _maxAge) == null ||
        _integer(maxWallJumpMs, 0, _maxAge) == null) {
      throw const FormatException('Invalid peer clock policy');
    }
  }
}

/// One instance per authenticated connection and ordered pair of clock eras.
/// The transport supplies a fresh opaque sessionId, authenticates frames before
/// dispatch and returns null from readLocal when that binding is no longer live.
/// Wire IDs provide correlation only. Never persist sessions.
class PeerClockSession {
  final ClockEraTracker _era;
  final String _localId;
  final String _sessionId;
  final String _peerId;
  final String _peerDeviceId;
  final PeerClockPolicy _policy;
  final PeerLocalSample? Function() _readLocal;
  bool _closed = false;
  int _sequence = 0;
  int _lastRequest = 0;
  // Expiry discards calibration bounds, never the era's rollback guard.
  int _lastPeerSend = 0;
  int? _pending;
  final _samples = <_Exchange>[];

  PeerClockSession(
    ClockEraTracker era,
    this._sessionId,
    this._peerId,
    this._peerDeviceId,
    this._policy,
    this._readLocal,
  ) : _era = era,
      _localId = era.currentClockId ?? '' {
    if (_localId.isEmpty ||
        _localId == _peerId ||
        !_id.hasMatch(_sessionId) ||
        !_id.hasMatch(_peerDeviceId) ||
        !_id.hasMatch(_peerId)) {
      throw const FormatException('Invalid peer clock binding');
    }
  }

  void close() {
    _closed = true;
    _pending = null;
    _samples.clear();
  }

  int? _tick() {
    if (_closed) return null;
    final s = _readLocal();
    if (s == null ||
        _era.currentClockId != _localId ||
        _integer(s.monoMs) == null ||
        _era.observeSample(
              monoMs: s.monoMs,
              wallMs: s.wallMs,
              maxWallJumpMs: _policy.maxWallJumpMs,
              accountScope: s.accountScope,
              sessionToken: s.sessionToken,
            ) !=
            null) {
      close();
      return null;
    }
    _samples.removeWhere((x) => s.monoMs - x.t1 > _policy.maxAgeMs);
    return s.monoMs;
  }

  Map<String, Object> _header(int sequence) => {
    'version': 1,
    'sessionId': _sessionId,
    'fromClockId': _localId,
    'toClockId': _peerId,
    'sequence': sequence,
  };

  int? _matchingSequence(Map message, Set<String> keys) {
    if (message.length != keys.length ||
        !keys.every(message.containsKey) ||
        message['version'] != 1 ||
        message['sessionId'] != _sessionId ||
        message['fromClockId'] != _peerId ||
        message['toClockId'] != _localId) {
      return null;
    }
    return _integer(message['sequence'], 1);
  }

  /// Each new request supersedes the pending request, including offline retries.
  Map<String, Object>? request() {
    final now = _tick();
    if (now == null || _sequence >= _maxTick) return null;
    _pending = now;
    return _header(++_sequence);
  }

  Map<String, Object>? respond(Object? request) {
    final received = _tick();
    if (received == null || request is! Map) return null;
    final sequence = _matchingSequence(request, _requestKeys);
    if (sequence == null || sequence <= _lastRequest) return null;
    _lastRequest = sequence;
    final sent = _tick();
    if (sent == null) return null;
    return {
      ..._header(sequence),
      'receivedMonoMs': received,
      'sentMonoMs': sent,
    };
  }

  bool accept(Object? reply) {
    final t4 = _tick();
    final t1 = _pending;
    if (t4 == null ||
        t1 == null ||
        reply is! Map ||
        _matchingSequence(reply, _replyKeys) != _sequence) {
      return false;
    }
    _pending = null;
    final t2 = _integer(reply['receivedMonoMs']);
    if (t2 == null) return false;
    final t3 = _integer(reply['sentMonoMs']);
    if (t3 == null) return false;
    if (t2 < _lastPeerSend || t3 < t2 || t3 - t2 > 2 * _maxAge) {
      close();
      return false;
    }
    _lastPeerSend = t3;
    if (t4 - t1 > _policy.maxRoundTripMs) return false;
    _samples.add((t1: t1, t2: t2, t3: t3, t4: t4));
    // Check agreement before eviction. Disjoint bounds invalidate the pairing.
    if (_offsetBounds(t3) == null) {
      close();
      return false;
    }
    if (_samples.length > _maxSamples) _samples.removeAt(0);
    return true;
  }

  // Local send precedes peer receipt. Peer send precedes local receipt.
  // Intersect these inequalities after expanding both for relative drift.
  (int, int)? _offsetBounds(int end) {
    final error = _policy.timestampErrorMs;
    int drift(int elapsed) =>
        (elapsed * _policy.maxRelativeDriftPpm + 999999) ~/ 1000000;
    var lower = -2 * _maxTick;
    var upper = 2 * _maxTick;
    for (final s in _samples) {
      if (end < s.t3 || end - s.t2 > 2 * _maxAge) return null;
      lower = math.max(lower, s.t1 - s.t2 - error - drift(end - s.t2));
      upper = math.min(upper, s.t4 - s.t3 + error + drift(end - s.t3));
    }
    return lower <= upper ? (lower, upper) : null;
  }

  /// Expand the local interval before checking the UTC anchor window.
  /// Only the current, independently verified anchor for this era can be used.
  AlignedInterval? align({
    required String deviceId,
    required String peerClockId,
    required int start,
    required int end,
    required VerifiedTimeAnchor anchor,
    required Map<String, Object?> policy,
    required int captureMs,
    required int samplingMs,
    required int roundingMs,
  }) {
    if (deviceId != _peerDeviceId || _integer(roundingMs, 0, _maxAge) == null) {
      return null;
    }
    final span = project(peerClockId, start, end);
    if (span == null || !identical(anchor, _era.currentAnchor)) return null;
    final u = span.uncertaintyMs;
    final local = _era.alignInterval(
      span.startMonoMs - u,
      span.endMonoMs + u,
      policy,
      captureMs,
      samplingMs,
    );
    if (local == null) return null;
    final peerClockMs =
        u +
        ((captureMs + samplingMs + roundingMs) * _policy.maxRelativeDriftPpm +
                999999) ~/
            1000000;
    final total = local.uncertaintyMs + peerClockMs;
    if (total + roundingMs > _maxAge) return null;
    final c = local.components;
    return AlignedInterval(
      startEpochMs: local.startEpochMs + u,
      endEpochMs: local.endEpochMs - u,
      uncertaintyMs: total,
      components: UncertaintyComponents(
        rttHalfMs: c.rttHalfMs,
        serverErrorMs: c.serverErrorMs,
        driftMs: c.driftMs,
        captureLatencyMs: c.captureLatencyMs,
        roundingMs: c.roundingMs,
        samplingMs: c.samplingMs,
        peerClockMs: peerClockMs,
        totalMs: total,
      ),
    );
  }

  RelativeInterval? project(String peerClockId, int start, int end) {
    final now = _tick();
    if (now == null ||
        _samples.isEmpty ||
        peerClockId != _peerId ||
        _integer(start, _samples.last.t3) == null ||
        _integer(end, start + 1) == null) {
      return null;
    }
    final bounds = _offsetBounds(end);
    if (bounds == null) return null;
    final (lower, upper) = bounds;
    final center = lower + (upper - lower) ~/ 2;
    final uncertainty = upper - center;
    if (uncertainty > _policy.maxUncertaintyMs ||
        start + lower < 0 ||
        end + upper > now) {
      return null;
    }
    return (
      clockId: _localId,
      startMonoMs: start + center,
      endMonoMs: end + center,
      uncertaintyMs: uncertainty,
    );
  }
}
