/// Top-level dependency injection and app router wire-up.
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'core/database/sqlite_store.dart';
import 'core/sync/sync_engine.dart';
import 'core/sync/firestore_client.dart';
import 'core/metrics/derived_feed.dart';
import 'core/providers/auth_provider.dart';
import 'core/providers/permissions_provider.dart';
import 'core/providers/dashboard_provider.dart';
import 'core/providers/analytics_provider.dart';
import 'core/providers/recovery_provider.dart';
import 'routing/app_router.dart';
import 'ui/theme/app_theme.dart';

class CogniTrackApp extends StatefulWidget {
  final SQLiteStore sqliteStore;
  final SyncEngine syncEngine;
  final bool hasSeenOnboarding;
  final FirestoreClient? derivedClient;
  // Passed from the flavor entrypoint (main_demo.dart vs main_live.dart).
  // true  → demo flavor: Google Sign-In bypassed, no Firestore writes.
  // false → live flavor: real Google Sign-In, full Firestore sync.
  final bool isDemo;
  final VoidCallback? onShutdown;
  final AuthProvider? authProvider;
  final bool Function()? sessionMatchesAuth;
  final Future<void> Function(bool)? onPermissionChanged;

  const CogniTrackApp({
    super.key,
    required this.sqliteStore,
    required this.syncEngine,
    required this.hasSeenOnboarding,
    this.onShutdown,
    this.derivedClient,
    this.authProvider,
    this.sessionMatchesAuth,
    this.onPermissionChanged,
    this.isDemo = false, // safe default — legacy main.dart passes nothing
  });

  @override
  State<CogniTrackApp> createState() => _CogniTrackAppState();
}

class _CogniTrackAppState extends State<CogniTrackApp>
    with WidgetsBindingObserver {
  DerivedMetricsFeed? _feed;
  late final AuthProvider _authProvider;
  late final PermissionsProvider _permissionsProvider;
  late final DashboardProvider _dashboardProvider;
  late final AnalyticsProvider _analyticsProvider;
  late final RecoveryProvider _recoveryProvider;
  late final router = buildRouter(
    authProvider: _authProvider,
    permissionsProvider: _permissionsProvider,
    sessionMatchesAuth: widget.sessionMatchesAuth,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final client = widget.derivedClient;
    if (!widget.isDemo && client != null) {
      _feed = DerivedMetricsFeed(
        watch: client.streamDerivedDay,
        isCurrent: () => client.isAuthenticated,
      );
    }
    _authProvider =
        widget.authProvider ??
        AuthProvider(
          hasSeenOnboarding: widget.hasSeenOnboarding,
          isDemo: widget.isDemo,
        );
    // Native capture starts only through the authenticated account callback.
    _permissionsProvider =
        PermissionsProvider(
            isDemo: widget.isDemo,
            onPermissionChanged: widget.onPermissionChanged,
          )
          ..check()
          ..startListening();
    _dashboardProvider = DashboardProvider(
      store: widget.sqliteStore,
      sync: widget.syncEngine,
      feed: _feed,
    );
    _analyticsProvider = AnalyticsProvider(
      store: widget.sqliteStore,
      feed: _feed,
    );
    _recoveryProvider = RecoveryProvider(
      store: widget.sqliteStore,
      feed: _feed,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _feed?.refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // BUG-02: stop() cancels the 15-min timer, connectivity subscription,
    // and removes the WidgetsBindingObserver — prevents timer/observer leak.
    widget.syncEngine.stop();
    widget.onShutdown?.call();
    router.dispose();
    if (widget.authProvider == null) _authProvider.dispose();
    _permissionsProvider.dispose();
    _dashboardProvider.dispose();
    _analyticsProvider.dispose();
    _recoveryProvider.dispose();
    _feed?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: _authProvider),
        ChangeNotifierProvider.value(value: _permissionsProvider),
        ChangeNotifierProvider.value(value: _dashboardProvider),
        ChangeNotifierProvider.value(value: _analyticsProvider),
        ChangeNotifierProvider.value(value: _recoveryProvider),
      ],
      child: MaterialApp.router(
        title: 'CogniTrack',
        theme: AppTheme.dark(),
        themeMode: ThemeMode.dark,
        routerConfig: router,
        debugShowCheckedModeBanner: false,
      ),
    );
  }
}
