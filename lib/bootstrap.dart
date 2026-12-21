/// Single startup path for live and demo builds.
library;

import 'dart:async';
import 'dart:io' as io;

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'core/cognitive_engine/models.dart';
import 'core/database/sqlite_store.dart';
import 'core/mock/mock_data_seeder.dart';
import 'core/sync/firestore_client.dart';
import 'core/sync/sync_engine.dart';
import 'firebase_options.dart';
import 'platform/android/usage_stats_collector.dart';
import 'platform/ios/background_sync.dart';
import 'platform/ios/manual_session_logger.dart';

enum AppMode {
  live,
  demo;

  bool get isDemo => this == demo;
  String get databaseName => isDemo ? 'cognitrack_demo.db' : 'cognitrack.db';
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
  final app = await prepareApplication(mode);
  runApp(
    MultiProvider(
      providers: [
        Provider<SQLiteStore>.value(value: app.sqliteStore),
        Provider<SyncEngine>.value(value: app.syncEngine),
      ],
      child: app,
    ),
  );
}

Future<CogniTrackApp> prepareApplication(AppMode mode) async {
  final store = SQLiteStore(dbName: mode.databaseName);
  final prefs = await SharedPreferences.getInstance();
  final hasSeenOnboarding =
      prefs.getBool(mode.isDemo ? 'onboarding_done_demo' : 'onboarding_done') ??
      false;

  if (mode.isDemo) {
    // Demo requires neither Firebase nor permissions or native collectors.
    await MockDataSeeder(store: store).seedAlways();
    return CogniTrackApp(
      sqliteStore: store,
      syncEngine: SyncEngine(
        store: store,
        client: FirestoreClient.demo(),
        isDemo: true,
      ),
      hasSeenOnboarding: hasSeenOnboarding,
      isDemo: true,
    );
  }

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  if (!kDebugMode) {
    FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;
    PlatformDispatcher.instance.onError = (error, stack) {
      FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
      return true;
    };
  }

  final sync = SyncEngine(store: store, client: FirestoreClient());
  store.onEventInserted = sync.triggerDebouncedSync;
  final authSubscription = FirebaseAuth.instance.authStateChanges().listen((
    user,
  ) {
    if (user != null) {
      unawaited(
        sync.registerDevice().catchError((Object error, StackTrace stack) {
          debugPrint('[bootstrap] registerDevice failed: $error\n$stack');
        }),
      );
    }
  });
  sync.start();
  UsageStatsCollector? collector;
  if (io.Platform.isIOS) {
    IOSBackgroundSync.initialize(sync);
    final logger = ManualSessionLogger(store: store);
    if (await logger.hasPermission()) logger.start();
  } else if (io.Platform.isAndroid) {
    collector = UsageStatsCollector();
    Future<void> persistEvents(List<AppEvent> events) async {
      for (final event in events) {
        await store.insertEvent(
          RawEventInsert(
            timestamp: event.timestamp,
            appId: event.appId,
            category: event.category.name,
            eventType: event.eventType.value,
            durationMs: event.durationMs,
            deviceType: event.deviceType.name,
          ),
        );
      }
    }

    collector.setUsageEventsHandler(persistEvents);
    try {
      if (await collector.hasPermission()) {
        await collector.startForegroundService();
        final now = DateTime.now();
        final midnight = DateTime(now.year, now.month, now.day);
        await persistEvents(
          await collector.queryEvents(
            startMs: midnight.millisecondsSinceEpoch,
            endMs: now.millisecondsSinceEpoch,
          ),
        );
        unawaited(sync.syncNow());
      }
    } catch (error) {
      // A missing permission or native plugin must not prevent startup.
      debugPrint('[bootstrap] Android tracking unavailable: $error');
    }
  }

  return CogniTrackApp(
    sqliteStore: store,
    syncEngine: sync,
    hasSeenOnboarding: hasSeenOnboarding,
    onShutdown: () {
      store.onEventInserted = null;
      unawaited(authSubscription.cancel());
      collector?.clearUsageEventsHandler();
      if (io.Platform.isIOS) IOSBackgroundSync.dispose();
    },
  );
}
