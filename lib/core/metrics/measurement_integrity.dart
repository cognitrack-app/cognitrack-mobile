part of 'activity_timeline.dart';

typedef _Part = ({
  _Window window,
  Map<String, _Snapshot> latest,
  _Counts counts,
});
typedef _Intervals = List<_Window>;
typedef _Evidence = ({
  _Intervals certain,
  _Intervals possible,
  _Intervals active,
  _Intervals inactive,
});
typedef _Row = ({_Device device, List<String> statuses, _Evidence evidence});
typedef _Metric = Map<String, Object?>;

Map<String, int> _bounds(int lower, int upper) => {
  'lower': lower,
  'upper': upper,
};
Map<String, int> _complement(int total, Map<String, int> range) =>
    _bounds(total - range['upper']!, total - range['lower']!);
_Intervals _all(Iterable<_Intervals> sets) =>
    sets.isEmpty ? [] : sets.reduce(_intersect);
_Metric _unavailable(String method, String reason) => {
  'method': method,
  'availability': 'unavailable',
  'confidence': 'none',
  'reason': reason,
  'value': null,
};

/// Project each bracket before clipping or merging, even for adjacent spans.
({String status, Map<String, Object?> source, _Evidence evidence}) _project(
  _Device device,
  _Part part,
) {
  final window = part.window;
  final snapshot = part.latest[device.id];
  final u = snapshot?.uncertainty;
  final spans = snapshot != null && u != null
      ? snapshot.spans
      : const <_Span>[];
  ({_Intervals certain, _Intervals possible, Map<String, int> range}) intervals(
    _State state,
  ) {
    final rows = spans.where((s) => s.state == state);
    final certain = _bound(rows, window, u ?? 0, false);
    final possible = _bound(rows, window, u ?? 0, true);
    return (
      certain: certain,
      possible: possible,
      range: _bounds(_duration(certain), _duration(possible)),
    );
  }

  final on = intervals(_State.active), off = intervals(_State.inactive);
  final certain = _union([...on.certain, ...off.certain]);
  final possible = _union([...on.possible, ...off.possible]);
  final coverage = _bounds(_duration(certain), _duration(possible));
  final status = switch (snapshot) {
    null => 'missing',
    _ when snapshot.spans.isEmpty => 'no-observations',
    _ when u == null => 'unaligned',
    _ when possible.isEmpty => 'no-observations',
    _ => 'aligned',
  };
  return (
    status: status,
    source: <String, Object?>{
      'deviceId': device.id,
      'deviceType': device.type.name,
      'status': status,
      'revision': snapshot?.revision,
      'version': snapshot?.version,
      'clockUncertaintyMs': u,
      'coverageMs': coverage,
      'unknownMs': _complement(window.endMs - window.startMs, coverage),
      'activeMs': status == 'aligned' ? on.range : null,
      'inactiveMs': status == 'aligned' ? off.range : null,
    },
    evidence: (
      certain: certain,
      possible: possible,
      active: on.certain,
      inactive: off.certain,
    ),
  );
}

/// Whole-window bounds. One installation can prove a union is active.
/// Ruling it out requires certain inactivity on every installation.
Map<String, Object?> _explain(
  _Window window,
  List<_Device> devices,
  List<_Part> parts,
  int gap,
) {
  final length = window.endMs - window.startMs;
  final slices = [
    for (final p in parts) [for (final d in devices) _project(d, p)],
  ];
  final rows = <_Row>[];
  for (var i = 0; i < devices.length; i++) {
    final pieces = [for (final slice in slices) slice[i]];
    rows.add((
      device: devices[i],
      statuses: [for (final p in pieces) p.status],
      evidence: (
        certain: pieces.expand((p) => p.evidence.certain).toList(),
        possible: pieces.expand((p) => p.evidence.possible).toList(),
        active: pieces.expand((p) => p.evidence.active).toList(),
        inactive: pieces.expand((p) => p.evidence.inactive).toList(),
      ),
    ));
  }
  final joint = _bounds(
    _duration(_all(rows.map((r) => r.evidence.certain))),
    _duration(_all(rows.map((r) => r.evidence.possible))),
  );
  final phones = rows.where((d) => d.device.type == _DeviceType.phone).toList();
  final desktops = rows
      .where((d) => d.device.type == _DeviceType.desktop)
      .toList();

  String? blocker(List<_Row> group) {
    if (rows.isEmpty) return 'no-devices';
    if (group.isEmpty) return 'device-class-absent';
    final absent = group.where((d) => d.evidence.possible.isEmpty);
    for (final reason in ['unaligned', 'no-observations', 'missing']) {
      if (absent.any((d) => d.statuses.contains(reason))) return reason;
    }
    return absent.isEmpty ? null : 'no-observations';
  }

  _Metric time(String method, String? reason, int lower, int upper) {
    if (reason != null) return _unavailable(method, reason);
    final exact = lower == upper;
    return {
      'method': method,
      'availability': exact ? 'complete' : 'partial',
      'confidence': exact ? 'exact' : 'bounded',
      'reason': exact ? null : 'incomplete-evidence',
      'value': _bounds(lower, upper),
    };
  }

  ({
    _Intervals active,
    _Intervals inactive,
    _Intervals coverage,
    _Intervals possible,
    String? reason,
    _Metric metric,
  })
  groupMetrics(List<_Row> group) {
    final active = _union(group.expand((d) => d.evidence.active));
    final inactive = _all(group.map((d) => d.evidence.inactive));
    final coverage = _union(group.expand((d) => d.evidence.certain));
    final possible = _union(group.expand((d) => d.evidence.possible));
    final reason =
        blocker(group) ?? (coverage.isEmpty ? 'uncertain-coverage' : null);
    return (
      active: active,
      inactive: inactive,
      coverage: coverage,
      possible: possible,
      reason: reason,
      metric: time(
        'union-active',
        reason,
        _duration(active),
        length - _duration(inactive),
      ),
    );
  }

  final phone = groupMetrics(phones),
      desktop = groupMetrics(desktops),
      overall = groupMetrics(rows);
  final missingClass = phones.isEmpty || desktops.isEmpty;
  final phoneDesktopCoverage = missingClass
      ? null
      : _bounds(
          _duration(_intersect(phone.coverage, desktop.coverage)),
          _duration(_intersect(phone.possible, desktop.possible)),
        );
  String? overlapBlocker() {
    if (phoneDesktopCoverage == null) {
      return rows.isEmpty ? 'no-devices' : 'device-class-absent';
    }
    if (phoneDesktopCoverage['upper'] == 0) return 'no-shared-coverage';
    return phoneDesktopCoverage['lower'] == 0 ? 'uncertain-coverage' : null;
  }

  final overlapReason = blocker(rows) ?? overlapBlocker();
  final overlap = time(
    'intersection-of-class-unions',
    overlapReason,
    _duration(_intersect(phone.active, desktop.active)),
    length - _duration(_union([...phone.inactive, ...desktop.inactive])),
  );
  final sum = time(
    'sum-per-installation',
    overall.reason,
    rows.fold<int>(0, (n, d) => n + _duration(d.evidence.active)),
    rows.fold<int>(0, (n, d) => n + length - _duration(d.evidence.inactive)),
  );

  _Metric candidates(bool crossClass) {
    const method = 'ordered-stop-start';
    final independent = parts.any(
      (p) => p.latest.values.any((s) => s.version == 2),
    );
    final blocked =
        blocker(rows) ??
        (rows.length < 2
            ? 'insufficient-devices'
            : crossClass && missingClass
            ? 'device-class-absent'
            : independent
            ? 'independent-brackets'
            : null);
    if (blocked != null) return _unavailable(method, blocked);
    final count = parts.fold<int>(
      0,
      (n, p) => n + (crossClass ? p.counts.crossClass : p.counts.total),
    );
    final reason = parts.any((p) => p.counts.ambiguous)
        ? 'ambiguous-transitions'
        : parts.length > 1
        ? 'partition-boundary'
        : joint['upper'] == 0
        ? 'no-shared-coverage'
        : joint['lower']! < length
        ? 'incomplete-evidence'
        : null;
    if (reason != null && count == 0) return _unavailable(method, reason);
    return {
      'method': method,
      'availability': reason == null ? 'complete' : 'partial',
      'confidence': reason == null ? 'exact' : 'minimum',
      'reason': reason,
      'value': count,
    };
  }

  return {
    'version': 1,
    'window': window.toJson(),
    'maxHandoffGapMs': gap,
    'partitions': [
      for (int i = 0; i < parts.length; i++)
        {
          'window': parts[i].window.toJson(),
          'sources': [for (final d in slices[i]) d.source],
        },
    ],
    'jointCoverageMs': joint,
    'jointUnknownMs': _complement(length, joint),
    'phoneDesktopCoverageMs': phoneDesktopCoverage,
    'metrics': {
      'deviceTimeMs': sum,
      'uniqueActiveTimeMs': overall.metric,
      'phoneActiveTimeMs': phone.metric,
      'desktopActiveTimeMs': desktop.metric,
      'phoneDesktopOverlapMs': overlap,
      'handoffCandidates': candidates(false),
      'phoneDesktopHandoffCandidates': candidates(true),
    },
  };
}
