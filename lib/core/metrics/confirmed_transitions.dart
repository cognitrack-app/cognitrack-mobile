import 'activity_timeline.dart';
import 'clock_provenance.dart';
import 'observation_qualification.dart';
import 'peer_clock.dart';

/// The trusted adapter must check current ownership and continuity for the
/// supplied installation and era. It returns a baseline, every confirmed edge
/// and a final coverage marker. Polls and delivery receipts are ineligible.
Map<String, dynamic>? qualifyConfirmedRun({
  required Map<String, Object?> device,
  required Object? window,
  required int revision,
  required ClockEraTracker era,
  required String source,
  required String clockId,
  required int endpointErrorMs,
  required Map<String, Object?> policy,
  required Object? Function(String deviceId, String source, String clockId)
  read,
  PeerClockSession? peerClock,
}) {
  final anchor = era.currentAnchor;
  final deviceId = device['deviceId'];
  if (anchor == null ||
      deviceId is! String ||
      !const {'macos', 'windows', 'android'}.contains(source) ||
      (source == 'android') != (device['deviceType'] == 'phone') ||
      (peerClock == null && clockId != era.currentClockId) ||
      endpointErrorMs < 1 ||
      endpointErrorMs > 60000) {
    return null;
  }
  final edges = read(deviceId, source, clockId);
  if (edges is! List ||
      edges.length < 2 ||
      edges.length > 50001 ||
      !identical(anchor, era.currentAnchor)) {
    return null;
  }

  final observations = <Map<String, Object?>>[];
  int? previousTick;
  String? previousState;
  for (var i = 0; i < edges.length; i++) {
    final edge = edges[i];
    if (edge is! Map ||
        edge.length != 3 ||
        edge['sequence'] is! int ||
        edge['sequence'] != i + 1) {
      return null;
    }
    final state = edge['state'];
    final mono = edge['monoMs'];
    if (state is! String ||
        mono is! int ||
        mono < 0 ||
        mono > 9007199254740991 ||
        (i == edges.length - 1
            ? state != 'closed'
            : state != 'active' && state != 'inactive')) {
      return null;
    }
    if (previousTick != null) {
      if (state == previousState || mono <= previousTick) return null;
      observations.add({
        'source': source,
        'clockId': clockId,
        'evidenceQuality': 'monotonic-bracketed',
        'kind': previousState == 'active'
            ? 'foreground-active'
            : 'confirmed-inactive',
        'monoStartMs': previousTick,
        'monoEndMs': mono,
        'captureLatencyMs': endpointErrorMs,
        'samplingUncertaintyMs': 0,
        'extraRoundingMs': 0,
        'reason': null,
      });
    }
    previousState = state;
    previousTick = mono;
  }
  final result = qualifyObservations(
    device: device,
    window: window,
    revision: revision,
    anchor: anchor,
    policy: policy,
    peerClock: peerClock,
    observations: observations,
  );
  final now = era.lastObservedMonoMs;
  if (now == null ||
      (peerClock == null && previousTick! > now) ||
      !const {
        'valid',
        'recalibrate-soon',
      }.contains(era.calibrationStatus(now, policy).status)) {
    return null;
  }
  final snapshot = result['snapshot'];
  if (snapshot is! Map ||
      !identical(anchor, era.currentAnchor) ||
      (result['diagnostics'] as Map)['boundaryClipped'] == true) {
    return null;
  }
  final spans = (snapshot['spans'] as List).cast<Map>();
  final error = snapshot['clockUncertaintyMs'];
  if (spans.length != observations.length || error is! int) return null;
  // Never stitch differently projected boundaries or guess the order of edges.
  for (var i = 0; i < spans.length; i++) {
    final span = spans[i];
    if (span['state'] != (edges[i] as Map)['state'] ||
        (span['endMs'] as int) - (span['startMs'] as int) <= 2 * error ||
        (i > 0 && spans[i - 1]['endMs'] != span['startMs'])) {
      return null;
    }
  }
  // Construct a canonical stream exclusively from the correlated run.
  return applyActivitySnapshot(null, {
    'version': 1,
    ...device,
    'window': window,
    'revision': revision,
    'clockUncertaintyMs': error,
    'spans': spans,
  });
}
