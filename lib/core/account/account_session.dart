/// Immutable ownership boundary for one authenticated app session.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

const _installationKey = 'cognitrack_installation_uuid_v1';

/// The stored random UUID is not a credential and is independent of hardware
/// model/build identifiers. A failed persistence attempt must fail closed.
Future<String> loadInstallationDeviceId(SharedPreferences prefs) async {
  var installation = prefs.getString(_installationKey);
  if (installation == null || installation.isEmpty) {
    installation = const Uuid().v4();
    if (!await prefs.setString(_installationKey, installation)) {
      throw StateError('Unable to persist installation identity');
    }
  }
  return sha256.convert(utf8.encode(installation)).toString();
}

class AccountSession {
  final String uid;
  final String deviceId;
  final String token;
  final int startedAtMs;
  final String? Function() _currentUid;
  bool _revoked = false;

  AccountSession({
    required this.uid,
    required this.deviceId,
    required String? Function() currentUid,
    int? startedAtMs,
  }) : _currentUid = currentUid,
       token = const Uuid().v4(),
       startedAtMs = startedAtMs ?? DateTime.now().millisecondsSinceEpoch {
    if (uid.isEmpty || deviceId.isEmpty) {
      throw ArgumentError('Owner and installation are required');
    }
  }

  /// Structured encoding prevents delimiter collisions and avoids raw UIDs in paths.
  String get storageKey =>
      sha256.convert(utf8.encode(jsonEncode([uid, deviceId]))).toString();
  String get databaseName => 'cognitrack_owner_$storageKey.db';
  bool get isCurrent => !_revoked && _currentUid() == uid;
  void revoke() => _revoked = true;
  void requireCurrent() {
    if (!isCurrent) throw StateError('Account session is no longer active');
  }

  /// Native background events are intervals ending at timestamp. Reject any
  /// span crossing the session boundary instead of attributing unknown history.
  bool acceptsCapturedInterval({
    required int timestamp,
    required int durationMs,
  }) =>
      isCurrent &&
      durationMs >= 0 &&
      timestamp >= startedAtMs &&
      timestamp - durationMs >= startedAtMs;
}
