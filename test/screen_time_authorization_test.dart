/// Phase 3D — Screen Time authorization probe tests.
///
/// Covers the honest-iOS-permission change:
///   - native map → IOScreenTimeInfo mapping
///   - MissingPluginException degradation (never a fabricated "granted")
///   - PermissionsProvider applying probe results
///   - demo mode never invoking the probe
library;

import 'package:cognitrack_mobile/core/providers/permissions_provider.dart';
import 'package:cognitrack_mobile/platform/ios/screen_time_authorization.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.cognitrack/screen_time');

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('IOScreenTimeInfo mapping', () {
    test('approvedWithDataAccess → captureAvailable', () {
      final info = ScreenTimeAuthorizationBridge.infoFromMap(const {
        'authorizationStatus': 'approvedWithDataAccess',
        'exportSupported': true,
        'deviceActivityAuthorized': true,
        'sharingEnabled': false,
      });
      expect(info.authorization, IOSAuthorizationState.approvedWithDataAccess);
      expect(info.captureAvailable, isTrue);
      expect(info.exportSupported, isTrue);
    });

    test('native interval status is fail-closed and reason is bounded', () {
      final real = ScreenTimeAuthorizationBridge.infoFromMap({
        'authorizationStatus': 'approvedWithDataAccess',
        'intervalTimelineAvailable': false,
        'intervalTimelineReason': 'aggregate-only-or-unentitled',
      });
      expect(real.intervalTimelineAvailable, isFalse);
      expect(real.intervalTimelineReason, 'aggregate-only-or-unentitled');
      final forged = ScreenTimeAuthorizationBridge.infoFromMap({
        'authorizationStatus': 'approvedWithDataAccess',
        'intervalTimelineAvailable': true,
        'intervalTimelineReason': 'com.example.private-app',
      });
      expect(forged.intervalTimelineAvailable, isFalse);
      expect(
        forged.intervalTimelineReason,
        'ios-interval-ingestion-unverified',
      );
    });

    test('approved → captureAvailable', () {
      final info = ScreenTimeAuthorizationBridge.infoFromMap(const {
        'authorizationStatus': 'approved',
      });
      expect(info.authorization, IOSAuthorizationState.approved);
      expect(info.captureAvailable, isTrue);
      expect(info.exportSupported, isFalse);
    });

    test('denied and notDetermined → NOT captureAvailable', () {
      for (final raw in ['denied', 'notDetermined']) {
        final info = ScreenTimeAuthorizationBridge.infoFromMap({
          'authorizationStatus': raw,
        });
        expect(info.captureAvailable, isFalse, reason: raw);
      }
    });

    test('unmapped status → unknown, captureAvailable false', () {
      final info = ScreenTimeAuthorizationBridge.infoFromMap(const {
        'authorizationStatus': 'somethingNewInFutureOS',
      });
      expect(info.authorization, IOSAuthorizationState.unknown);
      expect(info.captureAvailable, isFalse);
    });
  });

  group('ScreenTimeAuthorizationBridge channel behaviour', () {
    test('getStatus map is decoded from the native probe', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            expect(call.method, 'getStatus');
            return <String, Object?>{
              'authorizationStatus': 'approved',
              'exportSupported': true,
              'deviceActivityAuthorized': true,
              'sharingEnabled': true,
            };
          });

      final info = await ScreenTimeAuthorizationBridge.check();
      expect(info.captureAvailable, isTrue);
      expect(info.exportSupported, isTrue);
      expect(info.sharingEnabled, isTrue);
    });

    test(
      'missing native probe degrades to unsupported, never granted',
      () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              throw MissingPluginException();
            });

        final info = await ScreenTimeAuthorizationBridge.check();
        expect(info.authorization, IOSAuthorizationState.unsupported);
        expect(info.captureAvailable, isFalse);
      },
    );

    test('PlatformException degrades to unknown, never granted', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            throw PlatformException(code: 'boom');
          });

      final info = await ScreenTimeAuthorizationBridge.check();
      expect(info.authorization, IOSAuthorizationState.unknown);
      expect(info.captureAvailable, isFalse);
    });
  });

  group('PermissionsProvider iOS honesty', () {
    test('probe says approved → hasPermission true', () async {
      final provider = PermissionsProvider(
        iosProbe: () async => const IOScreenTimeInfo(
          authorization: IOSAuthorizationState.approved,
        ),
      );
      await provider.applyIosProbe();
      expect(provider.hasPermission, isTrue);
      expect(provider.isChecked, isTrue);
      expect(provider.iosScreenTimeInfo?.captureAvailable, isTrue);
    });

    test('probe says approvedWithDataAccess → hasPermission true', () async {
      final provider = PermissionsProvider(
        iosProbe: () async => const IOScreenTimeInfo(
          authorization: IOSAuthorizationState.approvedWithDataAccess,
        ),
      );
      await provider.applyIosProbe();
      expect(provider.hasPermission, isTrue);
    });

    test(
      'probe says denied → hasPermission false (no fabricated grant)',
      () async {
        final provider = PermissionsProvider(
          iosProbe: () async => const IOScreenTimeInfo(
            authorization: IOSAuthorizationState.denied,
          ),
        );
        await provider.applyIosProbe();
        expect(provider.hasPermission, isFalse);
        expect(provider.isChecked, isTrue);
      },
    );

    test(
      'probe unsupported → hasPermission false, app still checkable',
      () async {
        final provider = PermissionsProvider(
          iosProbe: () async => IOScreenTimeInfo.unsupported,
        );
        await provider.applyIosProbe();
        expect(provider.hasPermission, isFalse);
        expect(
          provider.iosScreenTimeInfo?.authorization,
          IOSAuthorizationState.unsupported,
        );
      },
    );

    test('demo mode short-circuits without invoking the probe', () async {
      var probeCalls = 0;
      final provider = PermissionsProvider(
        isDemo: true,
        iosProbe: () async {
          probeCalls++;
          return IOScreenTimeInfo.unsupported;
        },
      );
      await provider.check();
      expect(probeCalls, 0);
      expect(provider.hasPermission, isTrue); // demo simulates granted
      expect(provider.isChecked, isTrue);
    });
  });
}
