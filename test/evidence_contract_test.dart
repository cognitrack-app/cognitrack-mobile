/// Phase 5B.3A — Platform capability, evidence contract, and
/// device-state-interactive distinction verified against the shared corpus.
library;

import 'dart:convert';
import 'dart:io';

import 'package:cognitrack_mobile/core/metrics/clock_provenance.dart';
import 'package:cognitrack_mobile/core/metrics/evidence_contract.dart';
import 'package:cognitrack_mobile/core/metrics/observation_qualification.dart';
import 'package:cognitrack_mobile/platform/ios/ios_timeline_capability.dart';
import 'package:cognitrack_mobile/platform/ios/screen_time_authorization.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:cognitrack_mobile/platform/android/usage_stats_collector.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture =
      jsonDecode(
            File('test/fixtures/evidence-contract-v1.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  final clockFixture =
      jsonDecode(
            File('test/fixtures/clock-provenance-v1.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  final policy = Map<String, Object?>.from(clockFixture['policy'] as Map);

  group('platform capability and evidence contract (Phase 5B.3A)', () {
    for (final raw in fixture['androidCases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      final input = c['input'] as Map<String, dynamic>;
      test('android: ${c['name']}', () {
        final actual = evaluateAndroidCapability(
          targetSdk: input['targetSdk'] as int,
          hasUsagePermission: input['hasUsagePermission'] as bool,
          fgsMode: input['fgsMode'] as String,
          hasElapsedRealtimeNanos: input['hasElapsedRealtimeNanos'] as bool,
          captureRunning: input['captureRunning'] == true,
          monotonicPreviewRunning: input['monotonicPreviewRunning'] == true,
        );
        expect(actual, equals(c['expected']));
      });
    }

    for (final raw in fixture['iosCases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      final input = c['input'] as Map<String, dynamic>;
      test('ios: ${c['name']}', () {
        final actual = evaluateIosCapability(
          osExportSupported: input['osExportSupported'] as bool,
          authorizationStatus: input['authorizationStatus'] as String,
          euDataAccessEntitled: input['euDataAccessEntitled'] as bool,
          hardwareVerified: input['hardwareVerified'] as bool,
        );
        expect(actual, equals(c['expected']));
      });
    }

    for (final raw in fixture['desktopCases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      final input = c['input'] as Map<String, dynamic>;
      test('desktop: ${c['name']}', () {
        final actual = evaluateDesktopCapability(
          platform: input['platform'] as String,
          hasPermission: input['hasPermission'] as bool,
          eventDrivenActive: input['eventDrivenActive'] as bool,
        );
        expect(actual, equals(c['expected']));
      });
    }

    for (final raw in fixture['invalidReports'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      test('rejects invalid report: ${c['name']}', () {
        expect(
          () => parsePlatformCapability(c['report']),
          throwsA(isA<FormatException>()),
        );
      });
    }

    test(
      'native capability bridge fails closed on malformed or wrong-platform reply',
      () async {
        const channel = MethodChannel('com.cognitrack/usage_stats');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final report = evaluateAndroidCapability(
          targetSdk: 36,
          hasUsagePermission: true,
          fgsMode: 'special-use',
          hasElapsedRealtimeNanos: true,
          captureRunning: true,
        );
        messenger.setMockMethodCallHandler(channel, (_) async => report);
        expect(await UsageStatsCollector().getPlatformCapabilities(), report);
        messenger.setMockMethodCallHandler(
          channel,
          (_) async => {...report, 'appId': 'private.app'},
        );
        expect(await UsageStatsCollector().getPlatformCapabilities(), isNull);
        messenger.setMockMethodCallHandler(
          channel,
          (_) async => evaluateDesktopCapability(
            platform: 'macos',
            hasPermission: true,
            eventDrivenActive: false,
          ),
        );
        expect(await UsageStatsCollector().getPlatformCapabilities(), isNull);
        messenger.setMockMethodCallHandler(
          channel,
          (_) async => throw PlatformException(code: 'failed'),
        );
        expect(await UsageStatsCollector().getPlatformCapabilities(), isNull);
      },
    );

    test('IosTimelineCapability links to canonical evidence contract', () {
      final capability = IosTimelineCapability.evaluate(
        const IOScreenTimeInfo(
          exportSupported: true,
          authorization: IOSAuthorizationState.approvedWithDataAccess,
          deviceActivityAuthorized: true,
          sharingEnabled: false,
        ),
      );
      final report = capability.toCapabilityReport();
      expect(report['platform'], 'ios');
      expect(report['supportsIntervalTimeline'], isFalse);
      expect(report['supportsOverlapBounds'], isFalse);
      expect(report['reasons'], ['ios-eu-entitlement-required']);
    });

    test(
      'device-state-interactive is never promoted to active or inactive',
      () {
        final anchorResult = verifyTimeAuthorityEvidence(
          clockFixture['anchor'],
          'boot-A',
          policy,
        );
        expect(anchorResult.accepted, isTrue);

        final result = qualifyObservations(
          device: {'deviceId': 'phone-A', 'deviceType': 'phone'},
          window: {'startMs': 1734998400000, 'endMs': 1735084800000},
          revision: 1,
          anchor: anchorResult.verified,
          policy: policy,
          observations: [
            {
              'source': 'android',
              'kind': 'device-state-interactive',
              'evidenceQuality': 'monotonic-bracketed',
              'clockId': 'boot-A',
              'monoStartMs': 2100,
              'monoEndMs': 12100,
              'captureLatencyMs': 5,
              'samplingUncertaintyMs': 0,
              'extraRoundingMs': 0,
              'reason': 'screen-interactive',
            },
          ],
        );

        expect(result, {
          'status': 'unavailable',
          'snapshot': null,
          'diagnostics': {
            'acceptedObservationCount': 0,
            'unknownObservationCount': 1,
            'rejectedReasons': ['interactive-not-user-activity'],
            'boundaryClipped': false,
            'maxUncertaintyMs': null,
            'worstCaseUncertainty': null,
          },
        });
      },
    );
    test(
      'unverified wall projection is never qualified even with an anchor',
      () {
        final anchorResult = verifyTimeAuthorityEvidence(
          clockFixture['anchor'],
          'boot-A',
          policy,
        );
        expect(anchorResult.accepted, isTrue);

        final result = qualifyObservations(
          device: {'deviceId': 'phone-A', 'deviceType': 'phone'},
          window: {'startMs': 1734998400000, 'endMs': 1735084800000},
          revision: 1,
          anchor: anchorResult.verified,
          policy: policy,
          observations: [
            {
              'source': 'android',
              'kind': 'foreground-active',
              'evidenceQuality': 'monotonic-mapped',
              'clockId': 'boot-A',
              'monoStartMs': 2100,
              'monoEndMs': 12100,
              'captureLatencyMs': 5,
              'samplingUncertaintyMs': 0,
              'extraRoundingMs': 0,
              'reason': null,
            },
          ],
        );

        expect(result['status'], 'unaligned');
        expect(result['snapshot'], isNull);
      },
    );
  });
}
