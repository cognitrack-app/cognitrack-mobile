/// PermissionsProvider — platform-honest permission state.
///
/// Android: real Usage Stats permission via [UsageStatsCollector].
/// iOS (Phase 3D): real Screen Time / Family Controls authorization via
/// the native probe in `ScreenTimeAuthorization.swift`. The previous
/// unconditional `hasPermission = true` on iOS was replaced: capture is
/// now only "granted" when Apple actually authorized it. The app remains
/// fully usable without it — the router gates Android only, and iOS falls
/// back to manual session logging until authorization is granted.
library;

import 'dart:io' as io;
import 'package:flutter/widgets.dart';
import '../../platform/android/usage_stats_collector.dart';
import '../../platform/ios/screen_time_authorization.dart';

typedef IOScreenTimeProbe = Future<IOScreenTimeInfo> Function();

class PermissionsProvider extends ChangeNotifier with WidgetsBindingObserver {
  final bool isDemo;
  final Future<void> Function(bool)? onPermissionChanged;

  /// Injectable for tests; defaults to the real native probe on iOS.
  final IOScreenTimeProbe _iosProbe;

  PermissionsProvider({
    this.isDemo = false,
    this.onPermissionChanged,
    IOScreenTimeProbe? iosProbe,
  }) : _iosProbe = iosProbe ?? ScreenTimeAuthorizationBridge.check;

  bool _disposed = false;

  bool _hasPermission = false;
  bool _isChecked = false;
  bool _isListening = false;

  /// Latest iOS Screen Time snapshot (null before the first iOS check,
  /// or on non-iOS platforms). Exposed for future UI and capture gating.
  IOScreenTimeInfo? _iosInfo;
  IOScreenTimeInfo? get iosScreenTimeInfo => _iosInfo;

  bool get hasPermission => _hasPermission;
  bool get isChecked => _isChecked;

  /// Call from the owning widget's initState() to start lifecycle observation.
  void startListening() {
    if (_isListening) return;
    _isListening = true;
    WidgetsBinding.instance.addObserver(this);
  }

  /// Call from the owning widget's dispose() to stop lifecycle observation.
  void stopListening() {
    if (!_isListening) return;
    _isListening = false;
    WidgetsBinding.instance.removeObserver(this);
  }

  /// Re-check permission when the user returns from Android Settings.
  /// This is the correct replacement for the 500ms timer: the timer fires
  /// while the user is still in Settings (always sees denied), whereas
  /// AppLifecycleState.resumed fires only after the user has navigated back.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      check();
    }
  }

  Future<void> check() async {
    if (_disposed) return;
    if (isDemo) {
      // Demo simulates an authorized device without touching anything real.
      _hasPermission = true;
      _isChecked = true;
      notifyListeners();
      return;
    }
    if (io.Platform.isIOS) {
      await applyIosProbe();
      return;
    }
    if (!io.Platform.isAndroid) {
      _isChecked = true;
      notifyListeners();
      return;
    }
    final collector = UsageStatsCollector();
    _hasPermission = await collector.hasPermission();
    _isChecked = true;

    if (_disposed) return;
    // Only the owning account session can start or stop native capture.
    await onPermissionChanged?.call(_hasPermission);
    if (_disposed) return;
    notifyListeners();
  }

  /// Runs the injected iOS probe and applies its result.
  ///
  /// Honest state: automatic capture is available only when Apple actually
  /// authorized Screen Time access. Manual session logging and all other
  /// app functionality remain available either way. Separated from
  /// [check] so tests can exercise the iOS path on any host platform.
  @visibleForTesting
  Future<void> applyIosProbe() async {
    final info = await _iosProbe();
    if (_disposed) return;
    _iosInfo = info;
    _hasPermission = info.captureAvailable;
    _isChecked = true;
    notifyListeners();
  }

  Future<void> requestPermission() async {
    if (_disposed || isDemo) return;
    if (io.Platform.isIOS) {
      // Apple individual authorization sheet (Family Controls, iOS 16+).
      // The native probe returns the refreshed status; re-check afterwards
      // so lifecycle-resumed re-reads stay consistent.
      await ScreenTimeAuthorizationBridge.requestAuthorization();
      if (_disposed) return;
      await check();
      return;
    }
    if (!io.Platform.isAndroid) return;
    final collector = UsageStatsCollector();
    // Opens Android Settings — user may take 5-30s to find and toggle the
    // permission. Re-check is handled by didChangeAppLifecycleState.resumed
    // instead of a 500ms timer (which always fires before the user returns).
    await collector.requestPermission();
  }

  @override
  void dispose() {
    _disposed = true;
    stopListening();
    super.dispose();
  }
}
