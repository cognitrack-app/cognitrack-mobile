import 'dart:io';

import 'package:cognitrack_mobile/app.dart';
import 'package:cognitrack_mobile/bootstrap.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/providers/auth_provider.dart';
import 'package:cognitrack_mobile/core/providers/permissions_provider.dart';
import 'package:cognitrack_mobile/core/sync/firestore_client.dart';
import 'package:cognitrack_mobile/platform/android/usage_stats_collector.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('cognitrack-bootstrap-test');
    await databaseFactory.setDatabasesPath(temp.path);
    SharedPreferences.setMockInitialValues({'onboarding_done': true});
  });
  tearDown(() async {
    await temp.delete(recursive: true);
  });
  test(
    'demo boots with seeded isolated storage without Firebase initialization',
    () async {
      final app = await prepareApplication(AppMode.demo);
      expect(app, isA<CogniTrackApp>());
      expect(app.isDemo, isTrue);
      expect(app.hasSeenOnboarding, isFalse);
      expect(await app.sqliteStore.getMetricsHistory(days: 14), hasLength(14));
      final live = SQLiteStore();
      expect(await live.getMetricsHistory(), isEmpty);
      expect(Firebase.apps, isEmpty);
      app.syncEngine.stop();
      await app.sqliteStore.close();
      await live.close();
    },
  );
  test('demo sign-in, onboarding and sign-out are local only', () async {
    final auth = AuthProvider(isDemo: true);
    expect(auth.isChecked, isTrue);
    expect(auth.isAuthenticated, isFalse);
    await auth.signInWithGoogle();
    expect(auth.isAuthenticated, isTrue);
    await auth.completeOnboarding();
    expect(
      (await SharedPreferences.getInstance()).getBool('onboarding_done_demo'),
      isTrue,
    );
    await auth.signOut();
    expect(auth.isAuthenticated, isFalse);
    expect(Firebase.apps, isEmpty);
    auth.dispose();
  });
  test('demo permission check does not need native channels', () async {
    final permissions = PermissionsProvider(isDemo: true);
    await permissions.check();
    await permissions.requestPermission();
    expect(permissions.isChecked, isTrue);
    expect(permissions.hasPermission, isTrue);
    permissions.dispose();
  });
  test('demo transport has no authenticated cloud user', () async {
    final client = FirestoreClient.demo();
    expect(client.isAuthenticated, isFalse);
    await expectLater(
      client.registerDevice(
        deviceId: 'demo',
        platform: 'android',
        displayName: 'Demo',
      ),
      throwsStateError,
    );
  });
  test('missing usage stats plugin reports unavailable', () async {
    expect(await UsageStatsCollector().hasPermission(), isFalse);
  });
  test(
    'Android flavor mismatch is rejected and live keeps original database',
    () {
      expect(() => validateAppFlavor(AppMode.live, 'demo'), throwsStateError);
      expect(() => validateAppFlavor(AppMode.demo, 'live'), throwsStateError);
      expect(AppMode.live.databaseName, 'cognitrack.db');
      expect(AppMode.demo.databaseName, isNot(AppMode.live.databaseName));
    },
  );
}
