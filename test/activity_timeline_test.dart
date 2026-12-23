import 'dart:convert';
import 'dart:io';
import 'package:cognitrack_mobile/core/metrics/activity_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final fixture =
      jsonDecode(
            File('test/fixtures/activity-timeline-v1.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  final cases = (fixture['cases'] as List).cast<Map<String, Object?>>();
  final invalid = (fixture['invalid'] as List).cast<Map<String, Object?>>();
  for (final c in cases) {
    test(c['name'] as String, () {
      expect(
        aggregateActivityTimeline(
          c['window'],
          c['devices'],
          c['snapshots'],
          c['maxHandoffGapMs'],
        ),
        c['expected'],
      );
      expect(
        aggregateActivityTimeline(
          c['window'],
          c['devices'],
          (c['snapshots'] as List).reversed.toList(),
          c['maxHandoffGapMs'],
        ),
        c['expected'],
      );
    });
  }
  for (final c in invalid) {
    test('rejects ${c['name']}', () {
      expect(
        () => aggregateActivityTimeline(
          c['window'],
          c['devices'],
          c['snapshots'],
          c['maxHandoffGapMs'],
        ),
        throwsFormatException,
      );
    });
  }
  test(
    'pure replay contract replaces newer snapshots, ignores stale and duplicates, rejects equivocation',
    () {
      final snapshots =
          (cases.firstWhere(
                    (c) => (c['name'] as String).startsWith('late stale'),
                  )['snapshots']
                  as List)
              .cast<Map<String, Object?>>();
      final first = applyActivitySnapshot(null, snapshots[0]);
      final next = applyActivitySnapshot(first, snapshots[1]);
      expect(next['revision'], 2);
      expect(next['spans'], [
        {'startMs': 10, 'endMs': 40, 'state': 'active'},
      ]);
      expect(applyActivitySnapshot(next, snapshots[0]), next);
      expect(applyActivitySnapshot(next, snapshots[2]), next);
      expect(
        () => applyActivitySnapshot(next, {
          ...snapshots[2],
          'spans': [
            {'startMs': 10, 'endMs': 41, 'state': 'active'},
          ],
        }),
        throwsFormatException,
      );
      expect(
        () => applyActivitySnapshot(next, {
          ...snapshots[2],
          'deviceId': 'different',
        }),
        throwsFormatException,
      );
    },
  );
  const anchor = {
    'clockId': 'boot-A',
    'sentMonoMs': 1000,
    'receivedMonoMs': 1100,
    'serverEpochMs': 100000,
    'serverErrorMs': 5,
  };
  const policy = {
    'maxRoundTripMs': 200,
    'maxAgeMs': 10000,
    'maxDriftPpm': 1000,
  };
  test(
    'clock alignment is bounded by round trip, declared server error, drift and integer rounding',
    () {
      expect(alignMonotonicTimestamp(anchor, 'boot-A', 2100, policy), {
        'epochMs': 101050,
        'uncertaintyMs': 58,
      });
    },
  );
  test(
    'clock reset, old samples, unknown server accuracy and excessive round trip cannot assert alignment',
    () {
      expect(alignMonotonicTimestamp(anchor, 'boot-B', 2100, policy), isNull);
      expect(alignMonotonicTimestamp(anchor, 'boot-A', 1050, policy), isNull);
      expect(alignMonotonicTimestamp(anchor, 'boot-A', 12000, policy), isNull);
      expect(
        alignMonotonicTimestamp(
          {...anchor, 'serverErrorMs': null},
          'boot-A',
          2100,
          policy,
        ),
        isNull,
      );
      expect(
        alignMonotonicTimestamp(
          {...anchor, 'receivedMonoMs': 1300},
          'boot-A',
          2100,
          policy,
        ),
        isNull,
      );
    },
  );
  test(
    'odd round-trip midpoint and fractional drift round outwards independently',
    () {
      expect(
        alignMonotonicTimestamp(
          {...anchor, 'receivedMonoMs': 1101},
          'boot-A',
          1101,
          policy,
        ),
        {'epochMs': 100051, 'uncertaintyMs': 58},
      );
    },
  );
  test('clock conversion retains millisecond precision for a large tick', () {
    const sent = 9007199254740991 - 2000;
    expect(
      alignMonotonicTimestamp(
        {
          ...anchor,
          'sentMonoMs': sent,
          'receivedMonoMs': sent + 100,
          'serverEpochMs': 100001,
        },
        'boot-A',
        sent + 1101,
        policy,
      ),
      {'epochMs': 101052, 'uncertaintyMs': 58},
    );
  });
  test(
    'observation bounds contain independent per-millisecond oracle across offsets',
    () {
      var seed = 505;
      int random() {
        seed = (1664525 * seed + 1013904223) & 0xffffffff;
        return seed;
      }

      const window = {'startMs': 0, 'endMs': 24};
      const devices = [
        {'deviceId': 'phone-A', 'deviceType': 'phone'},
        {'deviceId': 'phone-B', 'deviceType': 'phone'},
        {'deviceId': 'desktop-A', 'deviceType': 'desktop'},
      ];
      for (var n = 0; n < 64; n++) {
        final flags = devices
            .map((_) => List.generate(24, (_) => (random() >> 24) % 3))
            .toList();
        for (final row in flags) {
          row[0] = 1;
        }
        final u = n % 3;
        final snapshots = List.generate(
          devices.length,
          (i) => {
            'version': 1,
            ...devices[i],
            'window': window,
            'revision': 1,
            'clockUncertaintyMs': u,
            'spans': [
              for (var t = 0; t < 24; t++)
                if (flags[i][t] != 0)
                  {
                    'startMs': t,
                    'endMs': t + 1,
                    'state': flags[i][t] == 2 ? 'active' : 'inactive',
                  },
            ],
          },
        );
        final result =
            aggregateActivityTimeline(
                  window,
                  devices,
                  snapshots,
                  10,
                )['observed']
                as Map;
        for (var a = -u; a <= u; a++) {
          for (var b = -u; b <= u; b++) {
            for (var c = -u; c <= u; c++) {
              final offsets = [a, b, c];
              var count = 0, unique = 0, phone = 0, desktop = 0, overlap = 0;
              for (var t = 0; t < 24; t++) {
                final active = List.generate(3, (i) {
                  final pos = t - offsets[i];
                  return pos >= 0 && pos < 24 && flags[i][pos] == 2;
                });
                count += active.where((v) => v).length;
                if (active.any((v) => v)) unique++;
                if (active[0] || active[1]) phone++;
                if (active[2]) desktop++;
                if ((active[0] || active[1]) && active[2]) overlap++;
              }
              for (final entry in {
                'deviceTimeMs': count,
                'uniqueActiveTimeMs': unique,
                'phoneActiveTimeMs': phone,
                'desktopActiveTimeMs': desktop,
                'phoneDesktopOverlapMs': overlap,
              }.entries) {
                final bounds = result[entry.key] as Map;
                expect(bounds['lower'], lessThanOrEqualTo(entry.value));
                expect(bounds['upper'], greaterThanOrEqualTo(entry.value));
                if (u == 0) {
                  expect(bounds, {'lower': entry.value, 'upper': entry.value});
                }
              }
            }
          }
        }
      }
    },
  );
  test(
    'oversized aggregate data is rejected before processing all intervals',
    () {
      const window = {'startMs': 0, 'endMs': 100};
      final devices = List.generate(
        5,
        (i) => {'deviceId': 'device-$i', 'deviceType': 'desktop'},
      );
      final snapshots = devices
          .map(
            (d) => {
              'version': 1,
              ...d,
              'window': window,
              'revision': 1,
              'clockUncertaintyMs': 0,
              'spans': List.filled(50000, {
                'startMs': 0,
                'endMs': 1,
                'state': 'active',
              }),
            },
          )
          .toList();
      expect(
        () => aggregateActivityTimeline(window, devices, snapshots, 10),
        throwsFormatException,
      );
    },
  );
}
