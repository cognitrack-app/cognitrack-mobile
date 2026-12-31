/// Read-only, local transition diagnostics. Receipt times describe delivery.
/// Neither these events nor sampled brackets establish a user activity edge.
library;

final _streamId = RegExp(
  r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
);

Never _invalid() => throw const FormatException('Invalid transition preview');

Map<String, Object?> _fields(Object? value, List<String> keys) {
  if (value is! Map ||
      value.length != keys.length ||
      !keys.every(value.containsKey)) {
    _invalid();
  }
  return {for (final k in keys) k: value[k]};
}

int _tick(Object? v) =>
    v is int && v >= 0 && v <= 9007199254740991 ? v : _invalid();

/// Replace the previous page. The prefix can be trimmed by age or size.
Map<String, Object?> parseLiveTransitions(Object? value) {
  final page = _fields(value, ['version', 'source', 'streamId', 'events']);
  final source = page['source'];
  final id = page['streamId'];
  final events = page['events'];
  if (_tick(page['version']) != 1 ||
      !const {'android', 'macos', 'windows'}.contains(source) ||
      id is! String ||
      !_streamId.hasMatch(id) ||
      events is! List ||
      events.length > 256) {
    _invalid();
  }

  final result = <Map<String, Object?>>[];
  int? firstEnd, previousEnd, previousSequence;
  for (final raw in events) {
    final entry = _fields(raw, [
      'sequence',
      'kind',
      'basis',
      'fromMonoMs',
      'toMonoMs',
    ]);
    final sequence = _tick(entry['sequence']);
    final start = _tick(entry['fromMonoMs']);
    final end = _tick(entry['toMonoMs']);
    firstEnd ??= end;
    if (sequence == 0 ||
        start > end ||
        (previousSequence != null && sequence != previousSequence + 1) ||
        (previousEnd != null && end < previousEnd) ||
        end - firstEnd > 300000) {
      _invalid();
    }
    final maxWidth = switch ((source, entry['basis'], entry['kind'])) {
      ('android', 'history-receipt', 'app-switch') => 1,
      (
        'android',
        'callback-receipt',
        'screen-on' || 'screen-off' || 'user-present',
      ) =>
        1,
      (
        'macos' || 'windows',
        'poll-bracket',
        'app-switch' || 'became-idle' || 'became-active',
      ) =>
        15001,
      ('macos' || 'windows', 'callback-receipt', 'tab-switch') => 2001,
      _ => _invalid(),
    };
    if (end - start > maxWidth) _invalid();
    previousEnd = end;
    previousSequence = sequence;
    result.add(entry);
  }
  return {...page, 'events': result};
}
