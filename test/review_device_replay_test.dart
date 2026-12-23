import 'dart:convert';
import 'dart:io';
import 'package:cloud_firestore/cloud_firestore.dart'
    show FieldPath, FieldValue;
import 'package:cognitrack_mobile/core/account/account_session.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/sync/firestore_client.dart';
import 'package:cognitrack_mobile/core/sync/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'account_isolation_test.dart' as harness;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('multi-phone-review');
    await databaseFactory.setDatabasesPath(temp.path);
  });
  tearDown(() async {
    await temp.delete(recursive: true);
  });

  test(
    'an offline snapshot from another phone must be written before ack',
    () async {
      final session = AccountSession(
        uid: 'A',
        deviceId: 'device-A',
        currentUid: () => 'A',
      );
      final p = harness.payload(
        'device-A',
        lastUpdated: '2025-01-01T10:00:00Z',
      );
      final b = harness.payload(
        'device-B',
        lastUpdated: '2025-01-01T11:00:00Z',
      );
      final firestore = harness.RecordingFirestore()
        ..existingDocument = {
          'userId': 'A',
          'date': p.date,
          'phoneMetrics': b.toFirestore(),
          'phoneMetricsByDevice': {'device-B': b.toFirestore()},
        };
      final client = FirestoreClient(
        session: session,
        firestore: firestore,
        auth: harness.FakeAuth()..currentUser = harness.FakeUser('A'),
      );
      final store = SQLiteStore.forAccount(session);
      final engine = SyncEngine(store: store, client: client);
      addTearDown(() async {
        engine.stop();
        await store.close();
      });
      await store.enqueuePendingSync(
        PendingSyncRow(
          date: p.date,
          payload: jsonEncode(p.toFirestore()),
          retryCount: 0,
          nextRetryAt: 0,
          status: 'pending',
        ),
      );
      final sync = await engine.syncNow();
      final pending = await store.getAllPendingSyncs();
      expect(sync, SyncResult.synced);
      expect(pending, isEmpty);
      expect(
        (firestore.writtenData?['phoneMetricsByDevice'] as Map?)?['device-A'],
        p.toFirestore(),
        reason: 'A was never stored, so acknowledging it loses its data',
      );
      expect(firestore.writtenData!.containsKey('phoneMetrics'), isFalse);
      expect(firestore.writtenData!['updatedAt'], isA<FieldValue>());
      expect(
        firestore.writtenOptions?.mergeFields,
        unorderedEquals([
          FieldPath(const ['userId']),
          FieldPath(const ['date']),
          FieldPath(const ['updatedAt']),
          FieldPath(const ['phoneMetricsByDevice', 'device-A']),
        ]),
      );
    },
  );
}
