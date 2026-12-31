import 'dart:convert';
import 'dart:io';
import 'package:cognitrack_mobile/core/account/account_session.dart';
import 'package:cognitrack_mobile/core/metrics/live_transitions.dart';
import 'package:cognitrack_mobile/platform/android/usage_stats_collector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final data =
      jsonDecode(
            File('test/fixtures/live-transitions-v1.json').readAsStringSync(),
          )
          as Map;
  final android = data['android'] as Map;
  final desktop = data['desktop'] as Map;
  test(
    'receipt order allows overlapping observations and equal delivery times',
    () {
      for (final page in [
        android,
        desktop,
        {...desktop, 'source': 'windows'},
      ]) {
        expect(parseLiveTransitions(page), page);
      }
      expect(
        identical(
          (parseLiveTransitions(android)['events'] as List).first,
          (android['events'] as List).first,
        ),
        isFalse,
      );
    },
  );
  test(
    'rejects private fields, clock errors, gaps, reordering and incompatible sources',
    () {
      for (final patch in data['badEvents'] as List) {
        final events = List.of(android['events'] as List);
        events[1] = {...events[1] as Map, ...patch as Map};
        expect(
          () => parseLiveTransitions({...android, 'events': events}),
          throwsFormatException,
        );
      }
      for (final patch in [
        {'account': 'private'},
        {'version': 2},
        {'source': 'ios'},
        {'source': 'windows'},
        {'streamId': 'private'},
        {'events': List.filled(257, null)},
        {
          'events': [null],
        },
      ]) {
        expect(
          () => parseLiveTransitions({...android, ...patch}),
          throwsFormatException,
        );
      }
    },
  );
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('com.cognitrack/usage_stats');
  test(
    'authenticated preview fails closed on wrong source, permission loss and mid-read revocation',
    () async {
      final session = AccountSession(
        uid: 'user',
        deviceId: 'phone',
        currentUid: () => 'user',
      );
      final collector = UsageStatsCollector();
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'readLiveTransitions');
        expect(call.arguments, {'token': session.token});
        switch (++calls) {
          case 1:
            return android;
          case 2:
            return desktop;
          case 3:
            return {...android, 'uid': 'private'};
          case 4:
            throw PlatformException(code: 'CAPTURE_DENIED');
          case 5:
            session.revoke();
            return android;
          default:
            fail('revoked session called native code');
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      expect(await collector.readLiveTransitions(session), android);
      for (var i = 0; i < 5; i++) {
        expect(await collector.readLiveTransitions(session), isNull);
      }
      expect(calls, 5);
    },
  );
}
