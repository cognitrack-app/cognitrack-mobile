/// Phase 5B.2 — Clock provenance, observation qualification, and iOS
/// capability gate tests verified against the shared core golden corpus.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cognitrack_mobile/core/metrics/activity_timeline.dart';
import 'package:cognitrack_mobile/core/metrics/clock_provenance.dart';
import 'package:cognitrack_mobile/core/metrics/observation_qualification.dart';
import 'package:cognitrack_mobile/platform/ios/ios_timeline_capability.dart';
import 'package:cognitrack_mobile/platform/ios/screen_time_authorization.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final fixture =
      jsonDecode(
            File('test/fixtures/clock-provenance-v1.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  final policy = Map<String, Object?>.from(fixture['policy'] as Map);

  VerifiedTimeAnchor mustAnchor() {
    final result = verifyTimeAuthorityEvidence(
      fixture['anchor'],
      'boot-A',
      policy,
    );
    expect(result.accepted, isTrue, reason: result.reason);
    return result.verified!;
  }

  group('clock provenance foundation (Phase 5B.2A)', () {
    for (final raw in fixture['anchorCases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      test('anchor: ${c['name']}', () {
        final actual = verifyTimeAuthorityEvidence(
          c['evidence'],
          c['activeClockId'] as String,
          policy,
        );
        expect(actual.toJson(), equals(c['expected']));
      });
    }

    for (final raw in fixture['calibrationCases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      test('calibration: ${c['name']}', () {
        final actual = evaluateCalibrationStatus(
          mustAnchor(),
          c['activeClockId'] as String,
          c['atMonoMs'] as int,
          policy,
        );
        expect(actual.toJson(), equals(c['expected']));
      });
    }

    for (final raw in fixture['partitionCases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      test('utc partition: ${c['name']}', () {
        final parts = partitionSpanByUtcDay(
          c['startMs'] as int,
          c['endMs'] as int,
          c['state'] as String,
          c['clockUncertaintyMs'] as int,
        );
        expect(parts.map((p) => p.toJson()).toList(), equals(c['expected']));
      });
    }

    test(
      'ClockEraTracker handles +8s local skew and invalidates on jump, account change, and calibration failure',
      () {
        final tracker = ClockEraTracker();
        tracker.beginEra(
          clockId: 'boot-A',
          monoMs: 1000,
          wallMs: 1735000008000,
          accountScope: 'acct-hash-1',
          sessionToken: 'sess-1',
        );
        expect(
          tracker.installAnchor(fixture['anchor'], policy).accepted,
          isTrue,
        );
        expect(
          tracker.observeSample(
            monoMs: 2100,
            wallMs: 1735000009100,
            maxWallJumpMs: 1000,
            accountScope: 'acct-hash-1',
            sessionToken: 'sess-1',
          ),
          isNull,
        );
        final aligned = tracker.alignInterval(2100, 7100, policy, 10, 2000);
        expect(aligned, isNotNull);
        expect(aligned!.startEpochMs, 1735000001050);
        expect(aligned.endEpochMs, 1735000006050);

        expect(
          tracker.observeSample(
            monoMs: 3100,
            wallMs: 1735000025000,
            maxWallJumpMs: 1000,
            accountScope: 'acct-hash-1',
            sessionToken: 'sess-1',
          ),
          ClockEraInvalidationReason.clockDiscontinuity,
        );
        expect(tracker.active, isFalse);
        expect(tracker.alignInterval(3100, 4100, policy, 0, 0), isNull);

        tracker.beginEra(
          clockId: 'boot-B',
          monoMs: 5000,
          wallMs: 1735000030000,
          accountScope: 'acct-hash-1',
          sessionToken: 'sess-2',
        );
        expect(
          tracker.observeSample(
            monoMs: 6000,
            wallMs: 1735000031000,
            maxWallJumpMs: 1000,
            accountScope: 'acct-hash-2',
            sessionToken: 'sess-2',
          ),
          ClockEraInvalidationReason.accountChanged,
        );

        tracker.beginEra(
          clockId: 'boot-C',
          monoMs: 7000,
          wallMs: 1735000032000,
          accountScope: 'acct-hash-2',
          sessionToken: 'sess-3',
        );
        tracker.invalidateCalibration();
        expect(tracker.active, isFalse);
        expect(
          tracker.invalidationReason,
          ClockEraInvalidationReason.calibrationInvalid,
        );
      },
    );
  });

  group('observation qualification (Phase 5B.2E)', () {
    for (final raw in fixture['qualificationCases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      test('qualify: ${c['name']}', () {
        final actual = qualifyObservations(
          device: c['device'],
          window: c['window'],
          revision: c['revision'],
          observations: c['observations'],
          anchor: c['useAnchor'] == true ? mustAnchor() : null,
          policy: policy,
        );
        expect(actual, equals(c['expected']));
      });
    }

    for (final raw in fixture['invalidQualificationCases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      test('rejects invalid observation: ${c['name']}', () {
        expect(
          () => qualifyObservations(
            device: c['device'],
            window: c['window'],
            revision: c['revision'],
            observations: c['observations'],
            anchor: mustAnchor(),
            policy: policy,
          ),
          throwsA(isA<FormatException>()),
        );
      });
    }

    test(
      'qualified phone + desktop feed directly into Phase 5A aggregateActivityTimeline',
      () {
        const window = {'startMs': 1734998400000, 'endMs': 1735084800000};
        final anchor = mustAnchor();
        final desktop = qualifyObservations(
          device: {'deviceId': 'desktop-A', 'deviceType': 'desktop'},
          window: window,
          revision: 1,
          anchor: anchor,
          policy: policy,
          observations: [
            {
              'source': 'macos',
              'kind': 'foreground-active',
              'evidenceQuality': 'monotonic-bracketed',
              'clockId': 'boot-A',
              'monoStartMs': 2000,
              'monoEndMs': 32000,
              'captureLatencyMs': 10,
              'samplingUncertaintyMs': 100,
              'extraRoundingMs': 0,
              'reason': null,
            },
          ],
        );
        final phone = qualifyObservations(
          device: {'deviceId': 'phone-A', 'deviceType': 'phone'},
          window: window,
          revision: 1,
          anchor: anchor,
          policy: policy,
          observations: [
            {
              'source': 'android',
              'kind': 'foreground-active',
              'evidenceQuality': 'monotonic-bracketed',
              'clockId': 'boot-A',
              'monoStartMs': 12000,
              'monoEndMs': 42000,
              'captureLatencyMs': 10,
              'samplingUncertaintyMs': 100,
              'extraRoundingMs': 0,
              'reason': null,
            },
          ],
        );
        final joint = aggregateActivityTimeline(
          window,
          [
            {'deviceId': 'desktop-A', 'deviceType': 'desktop'},
            {'deviceId': 'phone-A', 'deviceType': 'phone'},
          ],
          [desktop['snapshot'], phone['snapshot']],
          10000,
        );
        final observed = joint['observed'] as Map<String, dynamic>;
        final overlap =
            observed['phoneDesktopOverlapMs'] as Map<String, dynamic>;
        expect(overlap['lower'], greaterThan(19000));
        expect(overlap['upper'], lessThan(21000));
      },
    );
  });

  group('iOS timeline capability gate (Phase 5B.2D)', () {
    test(
      'remains unavailable even when Screen Time reports approvedWithDataAccess without verified interval ingestion',
      () {
        const info = IOScreenTimeInfo(
          authorization: IOSAuthorizationState.approvedWithDataAccess,
          exportSupported: true,
          deviceActivityAuthorized: true,
          sharingEnabled: true,
        );
        final capability = IosTimelineCapability.evaluate(info);
        expect(capability.intervalTimelineAvailable, isFalse);
        expect(capability.reason, 'ios-data-access-entitlement-unverified');

        final qualified = capability.qualifyUnavailable(
          device: const {'deviceId': 'iphone-1', 'deviceType': 'phone'},
          window: const {'startMs': 1734998400000, 'endMs': 1735084800000},
          revision: 1,
          policy: policy,
        );
        expect(qualified['status'], 'unavailable');
        expect(qualified['snapshot'], isNull);
      },
    );

    test('maps denied and unsupported Screen Time states honestly', () {
      expect(
        IosTimelineCapability.evaluate(
          const IOScreenTimeInfo(authorization: IOSAuthorizationState.denied),
        ).reason,
        'ios-screen-time-denied',
      );
      expect(
        IosTimelineCapability.evaluate(IOScreenTimeInfo.unsupported).reason,
        'ios-screen-time-unsupported',
      );
    });
  });

  group('independent provenance regressions', () {
    const policy = {'maxRoundTripMs': 200, 'maxAgeMs': 1000, 'maxDriftPpm': 0};
    const evidence = {
      'authorityId': 'audit',
      'protocol': 'nts',
      'authenticated': true,
      'accuracyBoundVerified': true,
      'clockId': 'era-A',
      'sentMonoMs': 0,
      'receivedMonoMs': 0,
      'serverEpochMs': 100000,
      'serverErrorMs': 0,
      'resolutionMs': 1,
    };
    const device = {'deviceId': 'desk-A', 'deviceType': 'desktop'};
    VerifiedTimeAnchor verified([Map<String, Object?> p = policy]) =>
        verifyTimeAuthorityEvidence(evidence, 'era-A', p).verified!;
    Map<String, Object?> mk(
      int s,
      int e, [
      Map<String, Object?> extra = const {},
    ]) => {
      'source': 'macos',
      'kind': 'foreground-active',
      'evidenceQuality': 'monotonic-bracketed',
      'clockId': 'era-A',
      'monoStartMs': s,
      'monoEndMs': e,
      'captureLatencyMs': 0,
      'samplingUncertaintyMs': 9,
      'extraRoundingMs': 0,
      'reason': null,
      ...extra,
    };
    Map<String, dynamic> qualify(
      List<Object?> observations, [
      Map<String, Object?> window = const {'startMs': 100000, 'endMs': 100500},
    ]) => qualifyObservations(
      device: device,
      window: window,
      revision: 1,
      observations: observations,
      anchor: verified(),
      policy: policy,
    );
    Object? bounds(Map<String, dynamic> q) {
      final snapshot = q['snapshot'] as Map<String, dynamic>;
      final result = aggregateActivityTimeline(
        snapshot['window'],
        [device],
        [snapshot],
        100,
      );
      return (result['observed'] as Map<String, dynamic>)['uniqueActiveTimeMs'];
    }

    test('independent adjacent intervals eroded before merging', () {
      final q = qualify([mk(100, 200), mk(200, 300)]);
      expect(bounds(q), {'lower': 160, 'upper': 220});
      expect(applyActivitySnapshot(null, q['snapshot']), q['snapshot']);
    });
    test('possible boundary-only evidence remains in both windows', () {
      final q = qualify(
        [mk(80, 100), mk(200, 240)],
        {'startMs': 100100, 'endMs': 100500},
      );
      expect(bounds(q), {'lower': 20, 'upper': 70});
      expect(
        (q['diagnostics'] as Map<String, dynamic>)['boundaryClipped'],
        isTrue,
      );
      expect(
        bounds(qualify([mk(100, 120)], {'startMs': 100000, 'endMs': 100100})),
        {'lower': 0, 'upper': 10},
      );
      expect(
        bounds(qualify([mk(80, 100)], {'startMs': 100100, 'endMs': 100500})),
        {'lower': 0, 'upper': 10},
      );
    });
    test(
      'sampled independent endpoints obey device, union and overlap bounds',
      () {
        final random = Random(12);
        const window = {'startMs': 100100, 'endMs': 100300};
        const phone = {'deviceId': 'phone', 'deviceType': 'phone'};
        final phoneAnchor = verifyTimeAuthorityEvidence(
          {...evidence, 'clockId': 'phone-clock', 'serverEpochMs': 99800},
          'phone-clock',
          policy,
        ).verified!;
        final segments = List.generate(6, (i) => (80 + i * 40, 120 + i * 40));
        for (var i = 0; i < 150; i++) {
          final a = segments.where((_) => random.nextInt(3) != 0).toList();
          final b = segments.where((_) => random.nextInt(3) != 0).toList();
          if (a.isEmpty || b.isEmpty) continue;
          final d = qualify([for (final (s, e) in a) mk(s, e)], window);
          final p = qualifyObservations(
            device: phone,
            window: window,
            revision: 1,
            observations: [
              for (final (s, e) in b)
                mk(s + 200, e + 200, {
                  'source': 'android',
                  'evidenceQuality': 'monotonic-bracketed',
                  'clockId': 'phone-clock',
                }),
            ],
            anchor: phoneAnchor,
            policy: policy,
          );
          Set<int> sample(List<(int, int)> spans) {
            final points = <int>{};
            for (final (s, e) in spans) {
              final start = s + random.nextInt(21) - 10,
                  end = e + random.nextInt(21) - 10;
              for (var t = max(100, start); t < min(300, end); t++) {
                points.add(t);
              }
            }
            return points;
          }

          final x = sample(a), y = sample(b);
          final observed =
              aggregateActivityTimeline(
                    window,
                    [device, phone],
                    [d['snapshot'], p['snapshot']],
                    100,
                  )['observed']
                  as Map<String, dynamic>;
          void check(String key, int actual) {
            final bound = observed[key] as Map<String, int>;
            expect(actual, inInclusiveRange(bound['lower']!, bound['upper']!));
          }

          check('deviceTimeMs', x.length + y.length);
          check('uniqueActiveTimeMs', x.union(y).length);
          check('phoneDesktopOverlapMs', x.intersection(y).length);
        }
      },
    );
    test('expiry and immutable uncertainty policy', () {
      final a = verified();
      final longer = {...policy, 'maxAgeMs': 10000};
      expect(
        evaluateCalibrationStatus(a, 'era-A', 1500, longer).status,
        'expired',
      );
      expect(
        alignMonotonicInterval(a, 'era-A', 1500, 1600, longer, 0, 0),
        isNull,
      );
      final drift = verified({...policy, 'maxDriftPpm': 10000});
      expect(
        alignMonotonicInterval(
          drift,
          'era-A',
          100,
          200,
          policy,
          0,
          0,
        )!.components.driftMs,
        3,
      );
      expect(() => drift.anchor['serverErrorMs'] = 500, throwsUnsupportedError);
    });
    test('pre-era and stale anchor rejected', () {
      final t = ClockEraTracker();
      t.beginEra(
        clockId: 'era-A',
        monoMs: 100,
        wallMs: 100100,
        accountScope: 'acct',
        sessionToken: 'session',
      );
      expect(
        t.installAnchor({
          ...evidence,
          'sentMonoMs': 90,
          'receivedMonoMs': 110,
        }, policy).accepted,
        isFalse,
      );
      expect(
        t.installAnchor({
          ...evidence,
          'sentMonoMs': 150,
          'receivedMonoMs': 160,
        }, policy).accepted,
        isTrue,
      );
      expect(
        t.installAnchor({
          ...evidence,
          'sentMonoMs': 120,
          'receivedMonoMs': 130,
        }, policy).accepted,
        isFalse,
      );
      expect(t.currentAnchor!.receivedMonoMs, 160);
    });
    test('iOS interval claim rejected', () {
      final q = qualifyObservations(
        device: {'deviceId': 'phone', 'deviceType': 'phone'},
        window: {'startMs': 100000, 'endMs': 100500},
        revision: 1,
        observations: [
          mk(100, 200, {'source': 'ios'}),
        ],
        anchor: verified(),
        policy: policy,
      );
      expect(q['status'], 'unavailable');
      expect(q['snapshot'], isNull);
    });
    test('unknown reason rejected rather than echoed', () {
      expect(
        () => qualify([
          mk(100, 200, {
            'kind': 'unknown-gap',
            'evidenceQuality': 'none',
            'reason': 'com.instagram.android',
          }),
        ]),
        throwsFormatException,
      );
    });
    test('wall only is unaligned', () {
      expect(
        qualify([
          mk(100, 200, {
            'evidenceQuality': 'wall-only',
            'clockId': null,
            'monoStartMs': null,
            'monoEndMs': null,
          }),
        ])['status'],
        'unaligned',
      );
    });
  });
}
