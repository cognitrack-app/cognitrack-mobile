/// Local-only activity timeline contract. Mirrors the TypeScript implementation
/// against one shared golden corpus. Gaps are unknown; half-open absolute-time
/// intervals carry no application identity or screen content.
library;

import 'dart:math' as math;

import 'local_day.dart';
export 'local_day.dart';
part 'measurement_integrity.dart';

const _maxWindowMs = 26 * 3600000;
const _maxEpochMs = 253402300799999;
const _maxSafeInteger = 9007199254740991;
const _maxDevices = 32;
const _maxSpans = 50000;
const _maxTotalSpans = 200000;
const _maxSnapshots = _maxDevices * 4;
const _maxHandoffGapMs = 60000;

Never _invalid(String message) =>
    throw FormatException('Invalid activity timeline: $message');

Map<String, Object?> _object(Object? value, List<String> keys) {
  if (value is! Map ||
      value.length != keys.length ||
      keys.any((key) => !value.containsKey(key))) {
    return _invalid('unexpected or missing fields');
  }
  return Map<String, Object?>.from(value);
}

int? _readInteger(Object? value, int min, int max) {
  // JSON numeric identity is mathematical, not Dart's int/double distinction.
  if (value is! num ||
      !value.isFinite ||
      value < min ||
      value > max ||
      value != value.truncate()) {
    return null;
  }
  return value.toInt();
}

bool _integer(Object? value, int min, int max) =>
    _readInteger(value, min, max) != null;

bool _id(Object? value) =>
    value is String && RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(value);

class _Window {
  final int startMs;
  final int endMs;
  const _Window(this.startMs, this.endMs);
  Map<String, dynamic> toJson() => {'startMs': startMs, 'endMs': endMs};
  bool same(_Window other) => startMs == other.startMs && endMs == other.endMs;
}

_Window _parseWindow(Object? value) {
  final x = _object(value, ['startMs', 'endMs']);
  final start = _readInteger(x['startMs'], 0, _maxEpochMs);
  final end = _readInteger(x['endMs'], 0, _maxEpochMs);
  if (start == null ||
      end == null ||
      end <= start ||
      end - start > _maxWindowMs) {
    return _invalid('window');
  }
  return _Window(start, end);
}

enum _DeviceType { phone, desktop }

enum _State { active, inactive }

class _Device {
  final String id;
  final _DeviceType type;
  const _Device(this.id, this.type);
}

_Device _identity(Object? id, Object? type) {
  if (!_id(id) || (type != 'phone' && type != 'desktop')) {
    return _invalid('device identity');
  }
  return _Device(id as String, _DeviceType.values.byName(type as String));
}

class _Span extends _Window {
  final _State state;
  const _Span(super.startMs, super.endMs, this.state);
  @override
  Map<String, dynamic> toJson() => {...super.toJson(), 'state': state.name};
}

class _Snapshot {
  final int version;
  final _Device device;
  final _Window window;
  final int revision;
  final int? uncertainty;
  final List<_Span> spans;
  const _Snapshot(
    this.version,
    this.device,
    this.window,
    this.revision,
    this.uncertainty,
    this.spans,
  );
  Map<String, dynamic> toJson() => {
    'version': version,
    'deviceId': device.id,
    'deviceType': device.type.name,
    'window': window.toJson(),
    'revision': revision,
    'clockUncertaintyMs': uncertainty,
    'spans': spans.map((s) => s.toJson()).toList(),
  };
}

int _order(_Window a, _Window b) {
  final start = a.startMs.compareTo(b.startMs);
  return start != 0 ? start : a.endMs.compareTo(b.endMs);
}

int _duration(List<_Window> intervals) =>
    intervals.fold(0, (sum, i) => sum + i.endMs - i.startMs);

_Snapshot _parseSnapshot(Object? value) {
  final x = _object(value, [
    'version',
    'deviceId',
    'deviceType',
    'window',
    'revision',
    'clockUncertaintyMs',
    'spans',
  ]);
  final device = _identity(x['deviceId'], x['deviceType']);
  final window = _parseWindow(x['window']);
  final revision = _readInteger(x['revision'], 1, _maxSafeInteger);
  final uncertainty = _readInteger(x['clockUncertaintyMs'], 0, _maxWindowMs);
  final raw = x['spans'];
  final version = _readInteger(x['version'], 1, 2);
  if (version == null ||
      (version == 2 && uncertainty == null) ||
      revision == null ||
      (x['clockUncertaintyMs'] != null && uncertainty == null) ||
      raw is! List ||
      raw.length > _maxSpans) {
    return _invalid('snapshot metadata');
  }
  final sorted = raw.map((v) {
    final s = _object(v, ['startMs', 'endMs', 'state']);
    final start = _readInteger(s['startMs'], 0, _maxEpochMs);
    final end = _readInteger(s['endMs'], 0, _maxEpochMs);
    final state = s['state'];
    if (start == null ||
        end == null ||
        end <= start ||
        (state != 'active' && state != 'inactive') ||
        (version == 1 && (start < window.startMs || end > window.endMs)) ||
        (version == 2 &&
            (end - start > _maxWindowMs ||
                end + uncertainty! <= window.startMs ||
                start - uncertainty >= window.endMs))) {
      return _invalid('span');
    }
    return _Span(start, end, _State.values.byName(state as String));
  }).toList()..sort(_order);
  final spans = <_Span>[];
  var activeEnd = -1, inactiveEnd = -1;
  for (final s in sorted) {
    if (version == 2) {
      if (s.state == _State.active) {
        if (s.startMs < inactiveEnd) return _invalid('contradictory spans');
        activeEnd = math.max(activeEnd, s.endMs);
      } else {
        if (s.startMs < activeEnd) return _invalid('contradictory spans');
        inactiveEnd = math.max(inactiveEnd, s.endMs);
      }
      final last = spans.isEmpty ? null : spans.last;
      if (last == null || !last.same(s) || last.state != s.state) spans.add(s);
      continue;
    }
    final last = spans.isEmpty ? null : spans.last;
    if (last != null && s.startMs < last.endMs && s.state != last.state) {
      return _invalid('contradictory spans');
    }
    if (last != null && s.startMs <= last.endMs && s.state == last.state) {
      spans[spans.length - 1] = _Span(
        last.startMs,
        math.max(last.endMs, s.endMs),
        s.state,
      );
    } else {
      spans.add(s);
    }
  }
  return _Snapshot(version, device, window, revision, uncertainty, spans);
}

bool _sameSnapshot(_Snapshot a, _Snapshot b) {
  if (a.version != b.version ||
      a.uncertainty != b.uncertainty ||
      a.spans.length != b.spans.length) {
    return false;
  }
  for (var i = 0; i < a.spans.length; i++) {
    final x = a.spans[i], y = b.spans[i];
    if (!x.same(y) || x.state != y.state) return false;
  }
  return true;
}

_Snapshot _chooseLatest(_Snapshot a, _Snapshot b) {
  if (a.device.id != b.device.id ||
      a.device.type != b.device.type ||
      !a.window.same(b.window)) {
    return _invalid('snapshot identity changed');
  }
  if (a.revision == b.revision) {
    if (!_sameSnapshot(a, b)) return _invalid('conflicting same revision');
    return a;
  }
  return a.revision > b.revision ? a : b;
}

/// Pure replacement rule. Actual durable revision allocation and authenticated
/// delivery must be introduced by the persistence/transport module.
Map<String, dynamic> applyActivitySnapshot(Object? existing, Object? incoming) {
  final next = _parseSnapshot(incoming);
  return (existing == null
          ? next
          : _chooseLatest(_parseSnapshot(existing), next))
      .toJson();
}

List<_Window> _union(Iterable<_Window> intervals) {
  final sorted = intervals.toList()..sort(_order);
  final result = <_Window>[];
  for (final x in sorted) {
    final last = result.isEmpty ? null : result.last;
    if (last != null && x.startMs <= last.endMs) {
      result[result.length - 1] = _Window(
        last.startMs,
        math.max(last.endMs, x.endMs),
      );
    } else {
      result.add(_Window(x.startMs, x.endMs));
    }
  }
  return result;
}

List<_Window> _intersect(List<_Window> a, List<_Window> b) {
  final result = <_Window>[];
  var i = 0, j = 0;
  while (i < a.length && j < b.length) {
    final left = a[i], right = b[j];
    final start = math.max(left.startMs, right.startMs);
    final end = math.min(left.endMs, right.endMs);
    if (end > start) result.add(_Window(start, end));
    if (left.endMs <= right.endMs) {
      i++;
    } else {
      j++;
    }
  }
  return result;
}

List<_Window> _bound(
  Iterable<_Span> spans,
  _Window window,
  int uncertainty,
  bool upper,
) {
  final shift = upper ? -uncertainty : uncertainty;
  final intervals = <_Window>[];
  for (final s in spans) {
    final start = math.max(window.startMs, s.startMs + shift);
    final end = math.min(window.endMs, s.endMs - shift);
    if (end > start) intervals.add(_Window(start, end));
  }
  return _union(intervals);
}

enum _TransitionKind { start, stop }

class _Transition {
  final _Snapshot source;
  final int at;
  final _TransitionKind kind;
  final _Span idle;
  const _Transition(this.source, this.at, this.kind, this.idle);
}

List<_Transition> _observedTransitions(_Snapshot source) {
  final result = <_Transition>[];
  final uncertainty = source.uncertainty!;
  for (var i = 1; i < source.spans.length; i++) {
    final a = source.spans[i - 1], b = source.spans[i];
    if (a.endMs != b.startMs || a.state == b.state) continue;
    final active = a.state == _State.active ? a : b;
    if (active.endMs - active.startMs <= 2 * uncertainty) continue;
    result.add(
      _Transition(
        source,
        b.startMs,
        a.state == _State.active ? _TransitionKind.stop : _TransitionKind.start,
        a.state == _State.inactive ? a : b,
      ),
    );
  }
  return result;
}

bool _coversInactive(_Snapshot source, int from, int to) {
  final u = source.uncertainty!;
  var lo = 0, hi = source.spans.length;
  while (lo < hi) {
    final mid = (lo + hi) ~/ 2;
    if (source.spans[mid].startMs <= from - u) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  final span = lo == 0 ? null : source.spans[lo - 1];
  return span != null &&
      span.state == _State.inactive &&
      span.startMs + u <= from &&
      span.endMs - u > to;
}

typedef _Counts = ({int total, int crossClass, bool ambiguous});
const _noCounts = (total: 0, crossClass: 0, ambiguous: false);

_Counts _handoffs(List<_Snapshot> sources, int maxGap) {
  // Independent v2 brackets do not prove a shared transition boundary.
  if (sources.any((s) => s.version == 2)) {
    return _noCounts;
  }
  final transitions = sources.expand(_observedTransitions).toList()
    ..sort((a, b) {
      final time = a.at.compareTo(b.at);
      if (time != 0) return time;
      return a.kind == b.kind ? 0 : (a.kind == _TransitionKind.stop ? -1 : 1);
    });
  var total = 0, phoneDesktop = 0;
  for (var i = 0; i + 1 < transitions.length; i++) {
    final a = transitions[i], b = transitions[i + 1];
    if (a.kind != _TransitionKind.stop ||
        b.kind != _TransitionKind.start ||
        a.source.device.id == b.source.device.id) {
      continue;
    }
    if ((i > 0 && transitions[i - 1].at == a.at) ||
        (i + 2 < transitions.length && transitions[i + 2].at == b.at)) {
      continue;
    }
    final ua = a.source.uncertainty!, ub = b.source.uncertainty!;
    final earliestStop = a.at - ua, latestStart = b.at + ub;
    if (a.at + ua > b.at - ub ||
        latestStart - earliestStop > maxGap ||
        a.idle.endMs - ua <= latestStart ||
        b.idle.startMs + ub >= earliestStop) {
      continue;
    }
    if (!sources.every(
      (s) =>
          identical(s, a.source) ||
          identical(s, b.source) ||
          _coversInactive(s, earliestStop, latestStart),
    )) {
      continue;
    }
    total++;
    if (a.source.device.type != b.source.device.type) phoneDesktop++;
  }
  final ambiguous = transitions.asMap().entries.any(
    (e) =>
        e.key + 2 < transitions.length &&
        transitions[e.key + 2].at == e.value.at,
  );
  return (total: total, crossClass: phoneDesktop, ambiguous: ambiguous);
}

typedef _Prepared = ({
  _Window window,
  List<_Device> devices,
  Map<String, _Snapshot> latest,
  int gap,
});

_Prepared _prepare(
  Object? windowInput,
  Object? devicesInput,
  Object? snapshotsInput,
  Object? gapInput,
) {
  final window = _parseWindow(windowInput);
  if (devicesInput is! List ||
      devicesInput.length > _maxDevices ||
      snapshotsInput is! List ||
      snapshotsInput.length > _maxSnapshots ||
      !_integer(gapInput, 0, _maxHandoffGapMs)) {
    return _invalid('input limits');
  }
  var inputSpans = 0;
  for (final raw in snapshotsInput) {
    final spans = raw is Map ? raw['spans'] : null;
    if (spans is List) inputSpans += spans.length;
    if (inputSpans > _maxTotalSpans) return _invalid('input limits');
  }
  final devices = devicesInput.map((v) {
    final x = _object(v, ['deviceId', 'deviceType']);
    return _identity(x['deviceId'], x['deviceType']);
  }).toList();
  final registry = {for (final d in devices) d.id: d};
  if (registry.length != devices.length) {
    return _invalid('duplicate expected device');
  }
  final latest = <String, _Snapshot>{};
  final snapshots = snapshotsInput.map(_parseSnapshot).toList()
    ..sort((a, b) => b.revision.compareTo(a.revision));
  for (final s in snapshots) {
    final expected = registry[s.device.id];
    if (expected == null ||
        expected.type != s.device.type ||
        !s.window.same(window)) {
      return _invalid('unexpected device or window');
    }
    final prior = latest[s.device.id];
    latest[s.device.id] = prior == null ? s : _chooseLatest(prior, s);
  }
  return (
    window: window,
    devices: devices,
    latest: latest,
    gap: (gapInput as num).toInt(),
  );
}

Map<String, dynamic> _observedTimeline(_Prepared input, _Counts counts) {
  final (:window, :devices, :latest, gap: _) = input;
  final sources = <_Snapshot>[];
  final coverage = devices.map((d) {
    final s = latest[d.id];
    if (s == null) {
      return {
        'deviceId': d.id,
        'status': 'missing',
        'observedMs': null,
        'certainObservedMs': null,
      };
    }
    final observed = _duration(_bound(s.spans, window, 0, false));
    if (s.spans.isEmpty) {
      return {
        'deviceId': d.id,
        'status': 'no-observations',
        'observedMs': 0,
        'certainObservedMs': 0,
      };
    }
    final uncertainty = s.uncertainty;
    if (uncertainty == null) {
      return {
        'deviceId': d.id,
        'status': 'unaligned',
        'observedMs': observed,
        'certainObservedMs': null,
      };
    }
    sources.add(s);
    return {
      'deviceId': d.id,
      'status': 'aligned',
      'observedMs': observed,
      'certainObservedMs': _duration(
        _bound(s.spans, window, uncertainty, false),
      ),
    };
  }).toList();
  if (devices.isEmpty || sources.length != devices.length) {
    return {'coverage': coverage, 'observed': null};
  }

  Map<String, int> calculate(bool upper) {
    final phone = <_Window>[], desktop = <_Window>[];
    var device = 0;
    for (final s in sources) {
      final intervals = _bound(
        s.spans.where((x) => x.state == _State.active),
        window,
        s.uncertainty!,
        upper,
      );
      device += _duration(intervals);
      (s.device.type == _DeviceType.phone ? phone : desktop).addAll(intervals);
    }
    final phoneUnion = _union(phone), desktopUnion = _union(desktop);
    return {
      'device': device,
      'unique': _duration(_union([...phoneUnion, ...desktopUnion])),
      'phone': _duration(phoneUnion),
      'desktop': _duration(desktopUnion),
      'overlap': _duration(_intersect(phoneUnion, desktopUnion)),
    };
  }

  final lower = calculate(false), upper = calculate(true);
  Map<String, int> bounds(String key) => {
    'lower': lower[key]!,
    'upper': upper[key]!,
  };
  final hasPhone = sources.any((s) => s.device.type == _DeviceType.phone);
  final hasDesktop = sources.any((s) => s.device.type == _DeviceType.desktop);
  return {
    'coverage': coverage,
    'observed': {
      'deviceTimeMs': bounds('device'),
      'uniqueActiveTimeMs': bounds('unique'),
      'phoneActiveTimeMs': hasPhone ? bounds('phone') : null,
      'desktopActiveTimeMs': hasDesktop ? bounds('desktop') : null,
      'phoneDesktopOverlapMs': hasPhone && hasDesktop
          ? bounds('overlap')
          : null,
      'handoffCandidates': counts.total,
      'phoneDesktopHandoffCandidates': counts.crossClass,
    },
  };
}

/// Alignment of subsequent observations only. The caller must establish the
/// server accuracy and drift bounds, authenticate the sample, and invalidate
/// clockId on any monotonic clock discontinuity.
Map<String, int>? alignMonotonicTimestamp(
  Map<String, Object?> anchor,
  String clockId,
  int at,
  Map<String, Object?> policy,
) {
  final sent = _readInteger(anchor['sentMonoMs'], 0, _maxSafeInteger);
  final received = _readInteger(anchor['receivedMonoMs'], 0, _maxSafeInteger);
  final epoch = _readInteger(anchor['serverEpochMs'], 0, _maxEpochMs);
  final error = _readInteger(anchor['serverErrorMs'], 0, _maxWindowMs);
  final maxRtt = _readInteger(policy['maxRoundTripMs'], 0, _maxWindowMs);
  final maxAge = _readInteger(policy['maxAgeMs'], 0, _maxWindowMs);
  final drift = _readInteger(policy['maxDriftPpm'], 0, 1000000);
  if (!_id(anchor['clockId']) ||
      clockId != anchor['clockId'] ||
      sent == null ||
      received == null ||
      received < sent ||
      !_integer(at, received, _maxSafeInteger) ||
      epoch == null ||
      error == null ||
      maxRtt == null ||
      maxAge == null ||
      drift == null) {
    return null;
  }
  final rtt = received - sent;
  if (rtt > maxRtt || at - received > maxAge) return null;
  final epochMs = epoch + (at - sent) - rtt ~/ 2;
  final uncertainty =
      (rtt / 2).ceil() + error + ((at - sent + 1) * drift / 1000000).ceil() + 1;
  return _integer(epochMs, 0, _maxEpochMs) &&
          _integer(uncertainty, 0, _maxWindowMs)
      ? {'epochMs': epochMs, 'uncertaintyMs': uncertainty}
      : null;
}

/// Only count transitions whose neighboring evidence survives clipping.
_Counts _transitionsFor(_Prepared input, _Window slice) {
  final sources = <_Snapshot>[];
  for (final device in input.devices) {
    final s = input.latest[device.id];
    if (s == null ||
        s.version != 1 ||
        s.uncertainty == null ||
        s.spans.isEmpty) {
      return _noCounts;
    }
    final spans = slice.same(input.window)
        ? s.spans
        : [
            for (final x in s.spans)
              if (x.endMs > slice.startMs && x.startMs < slice.endMs)
                _Span(
                  math.max(slice.startMs, x.startMs),
                  math.min(slice.endMs, x.endMs),
                  x.state,
                ),
          ];
    sources.add(
      _Snapshot(
        s.version,
        s.device,
        s.window,
        s.revision,
        s.uncertainty,
        spans,
      ),
    );
  }
  return _handoffs(sources, input.gap);
}

/// Compatibility API for observation-only bounds.
Map<String, dynamic> aggregateActivityTimeline(
  Object? window,
  Object? devices,
  Object? snapshots,
  Object? gap,
) {
  final input = _prepare(window, devices, snapshots, gap);
  return _observedTimeline(input, _transitionsFor(input, input.window));
}

/// Use integrity.metrics to report activity for the entire requested window.
Map<String, dynamic> measureActivityTimeline(
  Object? window,
  Object? devices,
  Object? snapshots,
  Object? gap,
) {
  final input = _prepare(window, devices, snapshots, gap);
  final counts = _transitionsFor(input, input.window);
  return {
    ..._observedTimeline(input, counts),
    'integrity': _explain(input.window, input.devices, [
      (window: input.window, latest: input.latest, counts: counts),
    ], input.gap),
  };
}

/// Project within each authenticated UTC partition before combining a civil day.
Map<String, dynamic> measureLocalDay(
  String date,
  String timeZone,
  Object? devices,
  Object? snapshots,
  Object? gap,
) {
  final window = _parseWindow(localDayWindow(date, timeZone));
  final policy = _prepare(window.toJson(), devices, [], gap);
  const day = 86400000;
  final groups = <int, List<Object?>>{
    for (int t = window.startMs ~/ day * day; t < window.endMs; t += day) t: [],
  };
  if (snapshots is! List || snapshots.length > _maxSnapshots * groups.length) {
    return _invalid('day inputs');
  }
  for (final row in snapshots) {
    final rawWindow = row is Map ? row['window'] : null;
    final group = rawWindow is Map ? groups[rawWindow['startMs']] : null;
    if (group == null) return _invalid('unexpected UTC partition');
    group.add(row);
  }
  final parts = <_Part>[];
  for (final entry in groups.entries) {
    final start = entry.key, end = start + day;
    final input = _prepare(
      {'startMs': start, 'endMs': end},
      devices,
      entry.value,
      gap,
    );
    final slice = _Window(
      math.max(window.startMs, start),
      math.min(window.endMs, end),
    );
    parts.add((
      window: slice,
      latest: input.latest,
      counts: _transitionsFor(input, slice),
    ));
  }
  return {
    'date': date,
    'timeZone': timeZone,
    'integrity': _explain(window, policy.devices, parts, policy.gap),
  };
}
