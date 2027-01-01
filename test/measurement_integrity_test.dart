import 'dart:convert';
import 'dart:io';
import 'package:cognitrack_mobile/core/metrics/activity_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('disjoint observations cannot establish zero simultaneous use', () {
    const window = {'startMs': 0, 'endMs': 600000};
    const devices = [
      {'deviceId': 'desk', 'deviceType': 'desktop'},
      {'deviceId': 'phone', 'deviceType': 'phone'},
    ];
    Map report(int offset) => measureActivityTimeline(window, devices, [
      for (int i = 0; i < 2; i++)
        {
          ...devices[i],
          'version': 2,
          'revision': 1,
          'window': window,
          'clockUncertaintyMs': 0,
          'spans': [
            {
              'state': i == 0 ? 'active' : 'inactive',
              'startMs': i * offset,
              'endMs': i * offset + 150000,
            },
            {
              'state': i == 0 ? 'inactive' : 'active',
              'startMs': i * offset + 150000,
              'endMs': i * offset + 300000,
            },
          ],
        },
    ], 4000);
    final a = report(0), b = report(300000);
    expect(a['observed'], b['observed']);
    final shared = a['integrity'] as Map, disjoint = b['integrity'] as Map;
    expect(shared['jointCoverageMs'], {'lower': 300000, 'upper': 300000});
    expect(disjoint['jointCoverageMs'], {'lower': 0, 'upper': 0});
    final metrics = shared['metrics'] as Map;
    expect((metrics['phoneDesktopOverlapMs'] as Map)['value'], {
      'lower': 0,
      'upper': 300000,
    });
    expect(
      ((disjoint['metrics'] as Map)['phoneDesktopOverlapMs'] as Map)['value'],
      isNull,
    );
    expect((metrics['handoffCandidates'] as Map)['value'], isNull);
  });
  test(
    'local midnight clips outside evidence after uncertainty projection',
    () {
      final start = DateTime.utc(2026, 1, 1).millisecondsSinceEpoch;
      final midnight = start + 23 * 3600000;
      const devices = [
        {'deviceId': 'desk', 'deviceType': 'desktop'},
        {'deviceId': 'phone', 'deviceType': 'phone'},
      ];
      Map report(int uncertainty) =>
          measureLocalDay('2026-01-01', 'Europe/Copenhagen', devices, [
                for (final device in devices)
                  {
                    ...device,
                    'version': 1,
                    'revision': 1,
                    'clockUncertaintyMs': uncertainty,
                    'window': {'startMs': start, 'endMs': start + 86400000},
                    'spans': [
                      {
                        'state': 'active',
                        'startMs': midnight,
                        'endMs': midnight + 1000,
                      },
                    ],
                  },
              ], 0)['integrity']
              as Map;
      final absent = report(0), uncertain = report(20);
      final part = (absent['partitions'] as List)[1] as Map;
      final source = (part['sources'] as List).first as Map;
      expect(source['status'], 'no-observations');
      expect(source['activeMs'], isNull);
      expect(source['inactiveMs'], isNull);
      Map overlap(Map r) =>
          (r['metrics'] as Map)['phoneDesktopOverlapMs'] as Map;
      expect(overlap(absent)['reason'], 'no-observations');
      expect(uncertain['jointCoverageMs'], {'lower': 0, 'upper': 20});
      expect(overlap(uncertain)['reason'], 'uncertain-coverage');
      expect(overlap(uncertain)['value'], isNull);
    },
  );
  Map load(String name) =>
      jsonDecode(File('test/fixtures/$name.json').readAsStringSync()) as Map;
  final corpus = load('measurement-integrity-v1');
  final originals = (load('activity-timeline-v1')['cases'] as List).cast<Map>();
  for (final c in (corpus['cases'] as List).cast<Map>()) {
    test('integrity: ${c['name']}', () {
      final input = originals.singleWhere((r) => r['name'] == c['name']);
      final window = input['window'] as Map,
          snapshots = input['snapshots'] as List;
      Map measure(List data) => measureActivityTimeline(
        window,
        input['devices'],
        data,
        input['maxHandoffGapMs'],
      );
      final calculated = measure(snapshots);
      final result = calculated['integrity'] as Map;
      final metrics = result['metrics'] as Map;
      final candidates = metrics['handoffCandidates'] as Map;
      expect(calculated['observed'], (input['expected'] as Map)['observed']);
      expect(result['jointCoverageMs'], c['joint']);
      if (c.containsKey('classJoint')) {
        expect(result['phoneDesktopCoverageMs'], c['classJoint']);
      }
      final length = (window['endMs'] as num) - (window['startMs'] as num);
      final joint = c['joint'] as Map;
      expect(result['jointUnknownMs'], {
        'lower': length - (joint['upper'] as int),
        'upper': length - (joint['lower'] as int),
      });
      expect((metrics['phoneDesktopOverlapMs'] as Map)['value'], c['overlap']);
      expect(candidates['value'], c['handoffs']);
      expect(candidates['reason'], c['reason']);
      expect(
        candidates['confidence'],
        c['handoffs'] == null
            ? 'none'
            : c['reason'] == null
            ? 'exact'
            : 'minimum',
      );
      for (final metric in metrics.values.cast<Map>()) {
        expect(metric['method'], isNotEmpty);
        expect(
          metric['value'] == null,
          metric['availability'] == 'unavailable',
        );
        expect(
          metric['confidence'] == 'exact',
          metric['availability'] == 'complete',
        );
      }
      expect(measure(snapshots.reversed.toList())['integrity'], result);
    });
  }
  for (final c in (corpus['days'] as List).cast<Map>()) {
    final date = c['date'] as String, zone = c['zone'] as String;
    test('$date $zone uses both local midnights', () {
      const devices = [
        {'deviceId': 'desk', 'deviceType': 'desktop'},
        {'deviceId': 'phone', 'deviceType': 'phone'},
      ];
      final window = localDayWindow(date, zone);
      expect(window, c['window']);
      const day = 86400000;
      final rows = [
        for (
          int t = window['startMs']! ~/ day * day;
          t < window['endMs']!;
          t += day
        )
          for (final d in devices)
            {
              ...d,
              'version': 1,
              'revision': 1,
              'clockUncertaintyMs': 0,
              'window': {'startMs': t, 'endMs': t + day},
              'spans': [
                {'startMs': t, 'endMs': t + day, 'state': 'active'},
              ],
            },
      ];
      final length = window['endMs']! - window['startMs']!;
      final report =
          measureLocalDay(date, zone, devices, rows, 1000)['integrity'] as Map;
      final metrics = report['metrics'] as Map;
      expect(report['jointCoverageMs'], {'lower': length, 'upper': length});
      expect(
        (metrics['phoneDesktopOverlapMs'] as Map)['value'],
        report['jointCoverageMs'],
      );
      expect((metrics['deviceTimeMs'] as Map)['value'], {
        'lower': length * 2,
        'upper': length * 2,
      });
      if (rows.length > 2) {
        expect((metrics['handoffCandidates'] as Map)['value'], isNull);
      }
      expect(
        () => measureLocalDay(date, zone, devices, [
          ...rows,
          {
            ...rows.first,
            'window': {'startMs': 0, 'endMs': day},
          },
        ], 0),
        throwsFormatException,
      );
    });
  }
  for (final pair in (corpus['invalidDays'] as List).cast<List>()) {
    test(
      'reject $pair',
      () => expect(
        () => localDayWindow(pair[0] as String, pair[1] as String),
        throwsA(anything),
      ),
    );
  }
}
