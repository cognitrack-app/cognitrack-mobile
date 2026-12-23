/// Firestore client — typed write of PhoneSyncPayload to Firestore.
/// Write path: users/{uid}/sessions/{YYYY-MM-DD} → phoneMetrics field.
/// Device registration: users/{uid}/devices/{deviceId}.
library;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import '../cognitive_engine/models.dart';
import '../account/account_session.dart';
import '../metrics/derived_day.dart';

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

    final incoming = DateTime.tryParse(payload.lastUpdated);
    if (incoming == null) {
      throw const FormatException('Invalid phone snapshot timestamp');
    }

    // Only a newer valid snapshot of THIS installation may supersede
    // an outbox row. A different phone's newer mirror is not an ack.
    await _firestore.runTransaction((txn) async {
      final snapshot = await txn.get(docRef);
      final ownerUid = _requireOwner(payload.deviceId); // recheck after await
      final existing = snapshot.data() ?? const <String, dynamic>{};
      final byDevice = existing['phoneMetricsByDevice'];
      final own = byDevice is Map ? byDevice[deviceKey] : null;
      final legacy = existing['phoneMetrics'];
      final ownTime = _snapshotTime(
        own,
        payload.date,
        deviceId: payload.deviceId,
      );
      final legacyTime = _snapshotTime(legacy, payload.date);
      final ownLegacyTime = _snapshotTime(
        legacy,
        payload.date,
        deviceId: payload.deviceId,
      );

      // Backfill the map from a newer legacy snapshot of the same
      // installation where necessary. Never discard newer measured data.
      if (ownLegacyTime != null &&
          ownLegacyTime.isAfter(incoming) &&
          (ownTime == null || ownLegacyTime.isAfter(ownTime))) {
        txn.set(
          docRef,
          {
            'userId': ownerUid,
            'date': payload.date,
            'updatedAt': FieldValue.serverTimestamp(),
            'phoneMetricsByDevice': {
              deviceKey: Map<String, dynamic>.from(legacy as Map),
            },
          },
          SetOptions(
            mergeFields: [
              'userId',
              'date',
              'updatedAt',
              FieldPath(['phoneMetricsByDevice', deviceKey]),
            ],
          ),
        );
        return;
      }
      if (ownTime != null && ownTime.isAfter(incoming)) {
        debugPrint(
          '[FirestoreClient] older same-device snapshot skipped for ${payload.date}',
        );
        return;
      }

      final write = buildPhoneMetricsWrite(ownerUid, payload);
      write['updatedAt'] = FieldValue.serverTimestamp();
      // The legacy mirror retains the newest valid snapshot of any phone;
      // its timestamp never prevents this device's own map entry updating.
      final mirror = legacyTime == null || !legacyTime.isAfter(incoming);
      if (!mirror) write.remove('phoneMetrics');
      txn.set(
        docRef,
        write,
        SetOptions(
          mergeFields: [
            'userId',
            'date',
            'updatedAt',
            FieldPath(['phoneMetricsByDevice', deviceKey]),
            if (mirror) 'phoneMetrics',
          ],
        ),
      );
    });
  }

  /// A timestamp alone is not proof of a persisted usable snapshot.
  static DateTime? _snapshotTime(
    Object? node,
    String date, {
    String? deviceId,
  }) {
    if (node is! Map ||
        node['date'] != date ||
        node['deviceId'] is! String ||
        (node['deviceId'] as String).trim().isEmpty ||
        (deviceId != null && node['deviceId'] != deviceId) ||
        !['android', 'ios'].contains(node['platform'])) {
      return null;
    }
    bool validNumber(Object? n) => n is num && n.isFinite && n >= 0;
    final hourly = node['hourlyLoad'];
    final category = node['categoryBreakdown'];
    if (hourly is! List ||
        hourly.length != 24 ||
        !hourly.every((n) => validNumber(n) && (n as num) <= 100) ||
        category is! Map ||
        ![
          'productive',
          'tools',
          'entertainment',
          'social',
          'passiveWaste',
        ].every(
          (k) => validNumber(category[k]) && (category[k] as num) <= 100,
        ) ||
        ![
          'cognitiveDebt',
          'cognitiveLoadPct',
          'wmCapacityRemaining',
          'residueAtEOD',
          'totalScreenTime',
          'totalSwitches',
          'totalPickups',
          'switchVelocityPeak',
          'peakLoadHour',
        ].every((k) => validNumber(node[k]))) {
      return null;
    }
    if ((node['cognitiveLoadPct'] as num) > 100 ||
        (node['wmCapacityRemaining'] as num) > 100 ||
        (node['peakLoadHour'] as num) > 23 ||
        (node['peakLoadHour'] as num) % 1 != 0) {
      return null;
    }
    final switches = node['hourlySwitches'];
    if (switches != null &&
        (switches is! List ||
            switches.length != 24 ||
            !switches.every(validNumber))) {
      return null;
    }
    if (node['totalTimeMs'] != null && !validNumber(node['totalTimeMs'])) {
      return null;
    }
    final ts = node['lastUpdated'];
    return ts is String ? DateTime.tryParse(ts) : null;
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

  /// Listen only within the current authenticated account, including cache metadata.
  Stream<DerivedSnapshot> streamDerivedDay(String date) {
    final uid = _uid;
    if (uid == null) return Stream.value(const DerivedSnapshot(null));
    return _firestore!
        .collection('users')
        .doc(uid)
        .collection('derived')
        .orderBy(FieldPath.documentId)
        .startAt([priorCalendarDate(date, 29)])
        .endAt([date])
        .snapshots(includeMetadataChanges: true)
        .map(
          (snap) => _uid == uid && snap.docs.isNotEmpty
              ? DerivedSnapshot(
                  snap.docs.last.data(),
                  documentDate: snap.docs.last.id,
                  fromCache: snap.metadata.isFromCache,
                )
              : DerivedSnapshot(null, fromCache: snap.metadata.isFromCache),
        );
  }
}
