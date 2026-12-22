/// Single startup path for live and demo builds.
library;

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'core/account/account_session.dart';
import 'core/account/live_account_host.dart';
import 'core/database/sqlite_store.dart';
import 'core/mock/mock_data_seeder.dart';
import 'core/sync/firestore_client.dart';
import 'core/sync/sync_engine.dart';
import 'firebase_options.dart';

enum AppMode {
  live,
  demo;

  bool get isDemo => this == demo;
  String get databaseName => isDemo
      ? 'cognitrack_demo.db'
      : throw StateError('Live storage requires an authenticated account');
}

/// Android native flavors and Dart entry points must agree. On iOS there is
/// currently no separate native demo scheme, so [flavor] is null.
void validateAppFlavor(AppMode mode, String? flavor) {
  if (flavor != null && flavor != mode.name) {
    throw StateError(
      'Build flavor $flavor does not match ${mode.name} entry point',
    );
  }
}

Future<void> bootstrap(AppMode mode) async {
  WidgetsFlutterBinding.ensureInitialized();
  validateAppFlavor(mode, appFlavor);
  if (mode.isDemo) {
    final app = await prepareDemoApplication();
    runApp(
      MultiProvider(
        providers: [
          Provider<SQLiteStore>.value(value: app.sqliteStore),
          Provider<SyncEngine>.value(value: app.syncEngine),
        ],
        child: app,
      ),
    );
    return;
  }
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  if (!kDebugMode) {
    FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;
    PlatformDispatcher.instance.onError = (error, stack) {
      FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
      return true;
    };
  }

  final prefs = await SharedPreferences.getInstance();
  final deviceId = await loadInstallationDeviceId(prefs);
  runApp(
    LiveAccountHost(
      auth: FirebaseAuth.instance,
      deviceId: deviceId,
      hasSeenOnboarding: prefs.getBool('onboarding_done') ?? false,
    ),
  );
}

Future<CogniTrackApp> prepareDemoApplication() async {
  final store = SQLiteStore(dbName: AppMode.demo.databaseName);
  final prefs = await SharedPreferences.getInstance();
  await MockDataSeeder(store: store).seedAlways();
  return CogniTrackApp(
    sqliteStore: store,
    syncEngine: SyncEngine(
      store: store,
      client: FirestoreClient.demo(),
      isDemo: true,
    ),
    hasSeenOnboarding: prefs.getBool('onboarding_done_demo') ?? false,
    isDemo: true,
  );
}
