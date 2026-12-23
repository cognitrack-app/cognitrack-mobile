/// Firestore client — typed write of PhoneSyncPayload to Firestore.
/// Write path: users/{uid}/sessions/{YYYY-MM-DD} → phoneMetrics field.
/// Device registration: users/{uid}/devices/{deviceId}.
library;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import '../cognitive_engine/models.dart';
import '../account/account_session.dart';

/// Firestore document field keys may not contain `.`, `/`, `[`, or `]`.
/// Device IDs are 64-char SHA-256 hex in production, but installation IDs
/// can be test/placeholder values — sanitise defensively so a write can
/// never fail on key syntax. Readers iterate the map, so the sanitised
/// form is stable.
String sanitizeFirestoreKey(String raw) =>
    raw.replaceAll(RegExp(r'[./\[\]]'), '_');

/// Pure builder for the session-document write map (testable without
/// Firebase). See [FirestoreClient.writePhoneMetrics] for the schema.
Map<String, dynamic> buildPhoneMetricsWrite(
  String uid,
  PhoneSyncPayload payload,
) {
  final firestoreMap = payload.toFirestore();
  return {
    // MEDIUM-3 FIX: always write the root 'date' field so the session
    // document is self-describing. Without this, when the phone is the
    // first agent to write for a day, the document has no root 'date'
    // field, causing computeDerivedDayMetrics() to emit date=undefined
    // into the DerivedDayMetrics document.
    // Rules require the authenticated UID on first document creation.
    'userId': uid,
    'date': payload.date,
    // Legacy mirror — newest writer wins here by design; the authoritative
    // per-device data lives in phoneMetricsByDevice.
    'phoneMetrics': firestoreMap,
    // Device-scoped authoritative summaries (Phase 3D.5).
    'phoneMetricsByDevice': {
      sanitizeFirestoreKey(payload.deviceId): firestoreMap,
    },
  };
}

class FirestoreClient {
  final FirebaseFirestore? _firestore;
  final FirebaseAuth? _auth;
  final AccountSession? _session;

  FirestoreClient({
    required AccountSession session,
    FirebaseFirestore? firestore,
    FirebaseAuth? auth,
  }) : _session = session,
       _firestore = firestore ?? FirebaseFirestore.instance,
       _auth = auth ?? FirebaseAuth.instance;

  /// An intentionally disconnected client for demo mode.
  FirestoreClient.demo() : _firestore = null, _auth = null, _session = null;

  String? get _uid {
    final session = _session;
    if (session == null ||
        !session.isCurrent ||
        _auth?.currentUser?.uid != session.uid) {
      return null;
    }
    return session.uid;
  }

  String _requireOwner(String deviceId) {
    final uid = _uid;
    if (uid == null || _session!.deviceId != deviceId) {
      throw StateError('Account or installation changed');
    }
    return uid;
  }

  bool get isAuthenticated => _uid != null;

  // ── Session writes ─────────────────────────────────────────────────────────

  /// Write PhoneSyncPayload to users/{uid}/sessions/{date}.
  /// Merges into the existing session document (preserves desktopSessions
  /// and other devices' entries).
  ///
  /// Phase 3D.5 (mobile side): writes BOTH the legacy `phoneMetrics` field
  /// (backward compatibility for existing readers — desktop tray popover,
  /// pre-migration Cloud Function documents) AND the device-scoped
  /// `phoneMetricsByDevice.{installationId}` map. Each installation writes
  /// only its own key, so two phones under the same account can no longer
  /// overwrite each other's daily summary. Core readers prefer the map and
  /// fall back to `phoneMetrics` for documents written before migration
  /// (see the coordinated cognitrack PR, repair/p03d-sync-schema).
  Future<void> writePhoneMetrics(PhoneSyncPayload payload) async {
    final uid = _requireOwner(payload.deviceId);
    final deviceKey = sanitizeFirestoreKey(payload.deviceId);
    final docRef = _firestore!
        .collection('users')
        .doc(uid)
        .collection('sessions')
        .doc(payload.date);

    // Stale-write guard (Phase 3D review): the offline outbox can replay an
    // OLDER snapshot after a newer one already landed (e.g. queue retry after
    // a direct sync, or a restored backup). A plain merge write would let the
    // stale payload clobber the newer summary. The transaction reads the
    // current document first and skips the write when the legacy mirror or
    // this device's map entry is already strictly newer. Skipping is safe:
    // the newer data is already in the cloud, so the stale queue row is
    // correctly acknowledged and dropped by the caller.
    await _firestore.runTransaction((txn) async {
      final ownerUid = _requireOwner(payload.deviceId);
      final snapshot = await txn.get(docRef);
      final existing = snapshot.data();
      if (existing != null &&
          _hasNewerSnapshot(existing, deviceKey, payload.lastUpdated)) {
        debugPrint(
          '[FirestoreClient] stale snapshot skipped for ${payload.date} '
          'device=$deviceKey (newer data already stored)',
        );
        return;
      }
      txn.set(
        docRef,
        buildPhoneMetricsWrite(ownerUid, payload),
        SetOptions(merge: true),
      );
    });
  }

  /// True when the document's legacy `phoneMetrics` mirror or this device's
  /// `phoneMetricsByDevice` entry carries a strictly newer `lastUpdated`
  /// than [incomingIso]. Malformed/missing timestamps never count as newer.
  static bool _hasNewerSnapshot(
    Map<String, dynamic> existing,
    String deviceKey,
    String incomingIso,
  ) {
    final incoming = DateTime.tryParse(incomingIso);
    if (incoming == null) return false;

    bool isStrictlyNewer(Object? node) {
      if (node is! Map) return false;
      final ts = node['lastUpdated'];
      if (ts is! String) return false;
      final parsed = DateTime.tryParse(ts);
      return parsed != null && parsed.isAfter(incoming);
    }

    final byDevice = existing['phoneMetricsByDevice'];
    return isStrictlyNewer(existing['phoneMetrics']) ||
        isStrictlyNewer(byDevice is Map ? byDevice[deviceKey] : null);
  }

  // ── Device registration ────────────────────────────────────────────────────

  /// Register this device on first launch.
  /// Path: users/{uid}/devices/{deviceId}
  ///
  /// Only sets `registeredAt` when the document is being created for the
  /// first time — SetOptions(merge:true) alone does NOT protect existing
  /// fields from being overwritten, mirroring the fix in desktop device.ts.
  Future<void> registerDevice({
    required String deviceId,
    required String platform,
    required String displayName,
  }) async {
    final uid = _requireOwner(deviceId);

    final docRef = _firestore!
        .collection('users')
        .doc(uid)
        .collection('devices')
        .doc(deviceId);

    // BUG-07: use a transaction so the existence check + conditional write are
    // atomic. Concurrent rapid relaunches can no longer both see !exists and
    // both stamp registeredAt, which would overwrite the original timestamp.
    await _firestore.runTransaction((txn) async {
      final snapshot = await txn.get(docRef);
      _requireOwner(deviceId);

      final data = <String, dynamic>{
        'platform': platform,
        'displayName': displayName,
        'lastSeen': FieldValue.serverTimestamp(),
        'agentType': 'phone',
      };

      if (!snapshot.exists) {
        // First registration — stamp registeredAt once and only once.
        data['registeredAt'] = FieldValue.serverTimestamp();
      }

      txn.set(docRef, data, SetOptions(merge: true));
    });
  }

  /// Update lastSeen on every sync.
  Future<void> updateDeviceLastSeen(String deviceId) async {
    final uid = _requireOwner(deviceId);

    await _firestore!
        .collection('users')
        .doc(uid)
        .collection('devices')
        .doc(deviceId)
        .update({'lastSeen': FieldValue.serverTimestamp()});
  }

  // ── User config ────────────────────────────────────────────────────────────

  /// Fetch user config preferences (thresholds, calibration data).
  Future<Map<String, dynamic>?> getUserConfig() async {
    final uid = _uid;
    if (uid == null) return null;

    final doc = await _firestore!
        .collection('users')
        .doc(uid)
        .collection('config')
        .doc('preferences')
        .get();

    return _uid == uid && doc.exists ? doc.data() : null;
  }

  // ── Session reads (for dashboard) ─────────────────────────────────────────

  /// Stream the derived metrics for today (written by Cloud Function).
  Stream<Map<String, dynamic>?> streamDerivedMetrics(String date) {
    final uid = _uid;
    if (uid == null) return Stream.value(null);

    return _firestore!
        .collection('users')
        .doc(uid)
        .collection('derived')
        .doc(date)
        .snapshots()
        .map((snap) => _uid == uid && snap.exists ? snap.data() : null);
  }
}
