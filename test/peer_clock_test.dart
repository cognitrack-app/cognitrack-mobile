import 'dart:convert';
import 'dart:io';
import 'package:cognitrack_mobile/core/metrics/activity_timeline.dart';
import 'package:cognitrack_mobile/core/metrics/confirmed_transitions.dart';
import 'package:cognitrack_mobile/core/metrics/clock_provenance.dart';
import 'package:cognitrack_mobile/core/metrics/observation_qualification.dart';
import 'package:cognitrack_mobile/core/metrics/peer_clock.dart';
import 'package:flutter_test/flutter_test.dart';

final fixture =
    jsonDecode(File('test/fixtures/peer-clock-v1.json').readAsStringSync())
        as Map<String, dynamic>;

class _Endpoint {
  final era = ClockEraTracker();
  late final PeerClockSession session;
  var mono = 0;
  var wallOffset = 50000;
  var owner = 'owner';
  var token = 'login';
  var trusted = true;

  _Endpoint({String local = 'desk', String remote = 'phone', Map? policy}) {
    era.beginEra(
      clockId: local,
      monoMs: 0,
      wallMs: wallOffset,
      accountScope: owner,
      sessionToken: token,
    );
    final config = {...fixture['policy'] as Map, ...?policy};
    session = PeerClockSession(
      era,
      'pair-1',
      remote,
      'device-B',
      PeerClockPolicy(
        maxRoundTripMs: config['maxRoundTripMs'],
        maxAgeMs: config['maxAgeMs'],
        maxRelativeDriftPpm: config['maxRelativeDriftPpm'],
        timestampErrorMs: config['timestampErrorMs'],
        maxUncertaintyMs: config['maxUncertaintyMs'],
        maxWallJumpMs: config['maxWallJumpMs'],
      ),
      () => trusted
          ? (
              monoMs: mono,
              wallMs: wallOffset + mono,
              accountScope: owner,
              sessionToken: token,
            )
          : null,
    );
  }

  bool exchange(List t) {
    mono = t[0];
    final request = session.request()!;
    mono = t[3];
    return session.accept({
      ...fixture['reply'] as Map,
      'sequence': request['sequence'],
      'receivedMonoMs': t[1],
      'sentMonoMs': t[2],
    });
  }
}

void main() {
  final cases = (fixture['cases'] as List).cast<Map<String, dynamic>>();
  final times = cases.first['times'] as List;
  for (final c in cases) {
    test(c['name'], () {
      final a = _Endpoint(policy: c['policy']);
      expect(a.exchange(c['times']), c['reject'] != true);
      if (c['next'] != null) expect(a.exchange(c['next']), isTrue);
      a.mono = c['now'];
      final input = (c['span'] as List).cast<int>();
      final span = a.session.project('phone', input.first, input.last);
      expect(
        span == null
            ? null
            : [span.startMonoMs, span.endMonoMs, span.uncertaintyMs],
        c['expected'],
      );
    });
  }

  test(
    'two endpoints serialize only clock data and consume each sequence once',
    () {
      final a = _Endpoint()..mono = 1000;
      final b = _Endpoint(local: 'phone', remote: 'desk')..mono = 5010;
      final request = a.session.request()!;
      expect(request, fixture['request']);
      expect(b.session.respond({...request, 'url': 'private'}), isNull);
      final reply = b.session.respond(jsonDecode(jsonEncode(request)));
      expect(reply, {...fixture['reply'] as Map, 'sentMonoMs': 5010});
      expect(b.session.respond(request), isNull);
      a.mono = 1020;
      expect(a.session.accept(jsonDecode(jsonEncode(reply))), isTrue);
      expect(a.session.accept(reply), isFalse);
      expect(a.era.currentAnchor, isNull);
    },
  );

  test('stale, self-certifying and cross-session frames cannot calibrate', () {
    final a = _Endpoint()..mono = 1000;
    a.session.request();
    a.session.request();
    a.mono = 1024;
    final reply = {...fixture['reply'] as Map, 'sequence': 2};
    for (final bad in [
      null,
      [],
      fixture['reply'],
      {...reply, 'sessionId': 'stale'},
      {...reply, 'fromClockId': 'other'},
      {...reply, 'toClockId': 'other'},
      {...reply, 'authenticated': true},
      {...reply, 'packageName': 'private'},
    ]) {
      expect(a.session.accept(bad), isFalse);
    }
    expect(a.session.project('phone', 5100, 5200), isNull);
    expect(a.session.accept(reply), isTrue);
    a.mono = 1300;
    expect(a.session.project('wrong', 5100, 5200), isNull);
    expect(a.session.project('phone', 5100, 5200), isNotNull);
  });

  for (final reason in [
    'owner',
    'login',
    'rollback',
    'wall',
    'revoked',
    'restart',
    'suspend',
  ]) {
    test('invalidates session on $reason', () {
      final a = _Endpoint();
      expect(a.exchange(times), isTrue);
      a.mono = 1300;
      switch (reason) {
        case 'owner':
          a.owner = 'other';
        case 'login':
          a.token = 'next';
        case 'rollback':
          a.mono = 200;
        case 'wall':
          a.wallOffset += 51;
        case 'revoked':
          a.trusted = false;
        case 'restart':
          a.era.beginEra(
            clockId: 'next',
            monoMs: 0,
            wallMs: 0,
            accountScope: a.owner,
            sessionToken: a.token,
          );
        case 'suspend':
          a.era.invalidate(ClockEraInvalidationReason.suspendResume);
      }
      expect(a.session.project('phone', 5100, 5200), isNull);
      a.trusted = true;
      expect(a.session.request(), isNull);
    });
  }

  test('incompatible samples clear the prior calibration', () {
    final a = _Endpoint();
    expect(a.exchange(times), isTrue);
    expect(a.exchange([1100, 7100, 7104, 1124]), isFalse);
    expect(a.session.request(), isNull);
  });

  test('offline expiry drops old bounds and a new exchange recovers', () {
    final a = _Endpoint();
    expect(a.exchange(times), isTrue);
    a.mono = 12000;
    expect(a.session.project('phone', 5100, 5200), isNull);
    expect(a.exchange([12000, 16010, 16014, 12024]), isTrue);
    a.mono = 13000;
    expect(a.session.project('phone', 16100, 16200)?.startMonoMs, 12100);
  });

  test('unsafe timestamps and invalid policy fail closed', () {
    for (final t in [double.nan, double.infinity, -1, 0.1, 1 << 48, '5010']) {
      expect(_Endpoint().exchange([1000, t, 5014, 1024]), isFalse);
    }
    for (final p in [
      {'maxAgeMs': 10},
      {'timestampErrorMs': 0},
      {'maxRelativeDriftPpm': -1},
    ]) {
      expect(() => _Endpoint(policy: p), throwsFormatException);
    }
  });

  test(
    'qualification requires an installed UTC anchor, direct evidence and bound installation',
    () {
      final a = _Endpoint();
      final data = fixture['integration'] as Map<String, dynamic>;
      final policy = data['policy'] as Map<String, Object?>;
      final anchor = data['anchor'] as Map;
      expect(a.exchange(times), isTrue);
      a.mono = 1300;
      Map run({Map changes = const {}, Map? device}) => qualifyObservations(
        device: device ?? data['device'],
        window: data['window'],
        revision: 1,
        policy: policy,
        anchor: a.era.currentAnchor,
        peerClock: a.session,
        observations: [
          {...data['observation'] as Map, ...changes},
        ],
      );
      expect(run()['status'], 'unaligned');
      expect(a.era.installAnchor(anchor, policy).accepted, isTrue);
      final result = run();
      final snapshot = result['snapshot'] as Map;
      final diagnostics = result['diagnostics'] as Map;
      final uncertainty = diagnostics['worstCaseUncertainty'] as Map;
      expect(snapshot['spans'], [data['expectedSpan']]);
      expect(snapshot['clockUncertaintyMs'], data['expectedUncertaintyMs']);
      expect(uncertainty['peerClockMs'], 12);
      for (final change in [
        {'source': 'ios'},
        {'evidenceQuality': 'wall-only'},
        {'evidenceQuality': 'monotonic-mapped'},
        {'kind': 'device-state-interactive'},
        {'reason': 'permission-lost'},
        {'clockId': 'desk'},
      ]) {
        expect(run(changes: change)['snapshot'], isNull);
      }
      expect(
        run(
          device: {...data['device'] as Map, 'deviceId': 'other'},
        )['snapshot'],
        isNull,
      );
      expect(
        a.era.installAnchor({
          ...anchor,
          'sentMonoMs': 1080,
          'receivedMonoMs': 1090,
        }, policy).accepted,
        isTrue,
      );
      expect(run()['snapshot'], isNull);
    },
  );

  test('expiry cannot hide a peer rollback within the same era', () {
    final a = _Endpoint();
    expect(a.exchange(times), isTrue);
    expect(a.exchange([12000, 50, 54, 12024]), isFalse);
    expect(a.session.request(), isNull);
  });
  test(
    'only a complete confirmed run can supply coherent handoff boundaries',
    () {
      final end = _Endpoint();
      final data = fixture['integration'] as Map<String, dynamic>;
      final device = data['device'] as Map<String, Object?>;
      final window = data['window'];
      final policy = data['policy'] as Map<String, Object?>;
      final cases =
          jsonDecode(
                File(
                  'test/fixtures/live-transitions-v1.json',
                ).readAsStringSync(),
              )
              as Map;
      final run = cases['confirmed'] as Map;
      final phone = run['phone'] as List;
      const desk = {'deviceId': 'device-A', 'deviceType': 'desktop'};
      expect(end.exchange(times), isTrue);
      end.mono = 2200;
      Map<String, dynamic>? remote(
        Object? edges, {
        String clockId = 'phone',
        String source = 'android',
        int error = 1,
        String? id,
        bool peer = true,
      }) => qualifyConfirmedRun(
        device: {...device, if (id != null) 'deviceId': id},
        window: window,
        revision: 1,
        era: end.era,
        source: source,
        clockId: clockId,
        endpointErrorMs: error,
        policy: policy,
        peerClock: peer ? end.session : null,
        read: (_, _, _) => edges,
      );
      Map<String, dynamic>? local() => qualifyConfirmedRun(
        device: desk,
        window: window,
        revision: 1,
        era: end.era,
        source: 'macos',
        clockId: 'desk',
        endpointErrorMs: 1,
        policy: policy,
        read: (_, _, _) => run['desktop'],
      );
      expect(remote(phone), isNull);
      expect(end.era.installAnchor(data['anchor'], policy).accepted, isTrue);
      expect(local(), isNull);
      final b = remote(phone)!;
      final a = local()!;
      expect([a['clockUncertaintyMs'], b['clockUncertaintyMs']], [14, 26]);
      Map aggregate(Map other, [int gap = 200]) =>
          aggregateActivityTimeline(
                window,
                [desk, device],
                [a, other, other],
                gap,
              )['observed']
              as Map;
      expect(aggregate(b)['phoneDesktopHandoffCandidates'], 1);
      expect(aggregate(b, 139)['handoffCandidates'], 0);
      expect(aggregate({...b, 'version': 2})['handoffCandidates'], 0);
      // The entire gap ± (14 + 26) ms must fit the 0..200 ms policy.
      for (var gap = -110; gap <= 250; gap++) {
        final edges = [
          phone[0],
          {...phone[1] as Map, 'monoMs': 5500 + gap},
          phone[2],
        ];
        final result = aggregate(remote(edges)!);
        final expected = gap >= 40 && gap <= 160 ? 1 : 0;
        expect(result['handoffCandidates'], expected);
        expect(result['phoneDesktopHandoffCandidates'], expected);
        expect(result['phoneDesktopOverlapMs'], {
          'lower': gap < -40 ? -gap - 40 : 0,
          'upper': gap < 40 ? 40 - gap : 0,
        });
      }
      const third = {'deviceId': 'third', 'deviceType': 'desktop'};
      final devices = [desk, device, third];
      expect(
        aggregateActivityTimeline(window, devices, [a, b], 200)['observed'],
        isNull,
      );
      final spans = (a['spans'] as List).cast<Map>();
      final busy = {
        ...a,
        ...third,
        'spans': [
          {...spans[0], 'endMs': spans[1]['endMs']},
        ],
      };
      expect(
        (aggregateActivityTimeline(window, devices, [
              a,
              b,
              busy,
            ], 200)['observed']
            as Map)['handoffCandidates'],
        0,
      );
      for (final patch in run['badEdges'] as List) {
        expect(
          remote([
            phone[0],
            {...phone[1] as Map, ...patch as Map},
            phone[2],
          ]),
          isNull,
        );
      }
      for (final value in [
        cases['android'],
        (cases['android'] as Map)['events'],
        b,
        null,
        phone.sublist(0, 2),
        phone.sublist(1),
      ]) {
        expect(remote(value), isNull);
      }
      expect(remote(phone, clockId: 'other'), isNull);
      expect(remote(phone, id: 'other'), isNull);
      expect(remote(phone, source: 'ios'), isNull);
      expect(remote(phone, error: 0), isNull);
      expect(remote(phone, peer: false), isNull);
      end.era.invalidateCalibration();
      expect(remote(phone), isNull);
      expect(local(), isNull);
    },
  );
}
