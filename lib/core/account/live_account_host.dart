/// Owns the live app's authenticated lifetime. No account data is reused by
/// a different router/provider tree, and old handles are revoked synchronously.
library;

import 'dart:async';
import 'dart:io' as io;

import 'package:firebase_auth/firebase_auth.dart' show FirebaseAuth;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../app.dart';
import '../../platform/android/account_capture.dart';
import '../../platform/ios/background_sync.dart';
import '../database/sqlite_store.dart';
import '../providers/auth_provider.dart';
import '../sync/firestore_client.dart';
import '../sync/sync_engine.dart';
import 'account_session.dart';

class LiveAccountHost extends StatefulWidget {
  final FirebaseAuth auth;
  final String deviceId;
  final bool hasSeenOnboarding;
  const LiveAccountHost({
    super.key,
    required this.auth,
    required this.deviceId,
    required this.hasSeenOnboarding,
  });

  @override
  State<LiveAccountHost> createState() => _LiveAccountHostState();
}

class _LiveAccountHostState extends State<LiveAccountHost> {
  late final AuthProvider _auth;
  late SQLiteStore _store;
  late SyncEngine _sync;
  FirestoreClient? _readClient;
  AccountSession? _session;
  AndroidAccountCapture? _capture;
  int _generation = 0;

  String? _currentUid() =>
      _auth.isAuthenticated &&
          widget.auth.currentUser?.uid == _auth.currentUser?.uid
      ? _auth.currentUser?.uid
      : null;

  @override
  void initState() {
    super.initState();
    _auth = AuthProvider(
      auth: widget.auth,
      hasSeenOnboarding: widget.hasSeenOnboarding,
    );
    _createSession(_currentUid());
    _auth.addListener(_handleAuth);
  }

  void _handleAuth() {
    final uid = _currentUid();
    if (uid == _session?.uid && (_session == null || _session!.isCurrent)) {
      return;
    }
    _retireSession();
    setState(() {
      _generation++;
      _createSession(uid);
    });
  }

  void _createSession(String? uid) {
    if (uid == null) {
      _session = null;
      _readClient = null;
      _capture = null;
      // A signed-out screen never opens an old user database or cloud client.
      _store = SQLiteStore.signedOut();
      _sync = SyncEngine(
        store: _store,
        client: FirestoreClient.demo(),
        isDemo: true,
      );
      return;
    }
    final session = AccountSession(
      uid: uid,
      deviceId: widget.deviceId,
      currentUid: _currentUid,
    );
    _session = session;
    final store = SQLiteStore.forAccount(session);
    _store = store;
    final capture = io.Platform.isAndroid
        ? AndroidAccountCapture(session: session, store: store)
        : null;
    _capture = capture;
    final client = FirestoreClient(session: session, auth: widget.auth);
    _readClient = client;
    final sync = SyncEngine(
      store: store,
      client: client,
      resolveDeviceId: () async => session.deviceId,
      beforeSync: capture?.drain,
    );
    _sync = sync;
    store.onEventInserted = sync.triggerDebouncedSync;
    sync.start();
    if (io.Platform.isIOS) IOSBackgroundSync.initialize(sync);
    // Registration and resume of an owned outbox do not depend on Android usage permission.
    unawaited(
      sync.registerDevice().catchError((Object error) {
        debugPrint('[account] registration failed: $error');
      }),
    );
    unawaited(sync.syncNow());
  }

  void _retireSession() {
    _session?.revoke();
    _store.onEventInserted = null;
    _sync.stop();
    if (io.Platform.isIOS) IOSBackgroundSync.dispose();
    final capture = _capture;
    if (capture != null) unawaited(capture.stop());
    unawaited(
      _store.close().catchError((Object error) {
        debugPrint('[account] store close failed: $error');
      }),
    );
  }

  @override
  void dispose() {
    _auth.removeListener(_handleAuth);
    _retireSession();
    _auth.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final capture = _capture;
    return MultiProvider(
      key: ValueKey(_generation),
      providers: [
        Provider<SQLiteStore>.value(value: _store),
        Provider<SyncEngine>.value(value: _sync),
      ],
      child: CogniTrackApp(
        sqliteStore: _store,
        syncEngine: _sync,
        hasSeenOnboarding: widget.hasSeenOnboarding,
        authProvider: _auth,
        derivedClient: _readClient,
        sessionMatchesAuth: () => session?.isCurrent ?? !_auth.isAuthenticated,
        onPermissionChanged: capture == null
            ? null
            : (granted) => granted ? capture.start() : capture.stop(),
      ),
    );
  }
}
