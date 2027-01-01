// Run explicitly with COGNITRACK_CORE pointing to a built desktop workspace.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cognitrack_mobile/core/account/account_session.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/sync/peer/phone_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test/support/peer_vault.dart';

void main() {
  test(
    'desktop and phone pair, sync corrections, reopen, drain and revoke',
    () async {
      final core = Platform.environment['COGNITRACK_CORE']!;
      final desktop = await Process.start('node', [
        '$core/apps/desktop/scripts/peer-interop.cjs',
      ]);
      final errors = desktop.stderr.transform(utf8.decoder).join();
      final input = StreamIterator(
        desktop.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      Future<dynamic> read() async {
        if (!await input.moveNext().timeout(const Duration(seconds: 15))) {
          fail(await errors);
        }
        return jsonDecode(input.current);
      }

      final root = await Directory.systemTemp.createTemp('ct-phone-');
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await databaseFactory.setDatabasesPath(root.path);
      final day = DateTime.utc(2026).millisecondsSinceEpoch;
      final owner = AccountSession(
        uid: 'peer-test',
        deviceId: 'phone',
        currentUid: () => 'peer-test',
      );
      final vault = MemoryVault();
      final store = SQLiteStore.forAccount(owner);
      final link = PhoneLink(store, vault, () => day, (_) => 0);
      addTearDown(() async {
        desktop.kill();
        link.close();
        await store.close();
        await root.delete(recursive: true);
      });
      desktop.stdin.writeln(await link.answerInPerson(await read() as String));
      await link.confirmInPerson(await read() as String);
      for (int rev = 1; rev <= 3; rev++) {
        var pair = await link.resume();
        if (rev < 3) {
          await pair.replay.commit(rev, [
            {
              'deviceId': 'phone',
              'deviceType': 'phone',
              'version': 2,
              'revision': rev,
              'window': {'startMs': day, 'endMs': day + 86400000},
              'clockUncertaintyMs': 0,
              'spans': [
                {
                  'state': 'active',
                  'startMs': day + 3100 + 1000 * rev,
                  'endMs': day + 10100,
                },
              ],
            },
          ]);
        }
        if (rev == 1) {
          // Corrupted packet, then lost receipt. Neither may clear the outbox.
          for (int attempt = 0; attempt < 2; attempt++) {
            await expectLater(
              pair.sync('127.0.0.1', await read() as int),
              throwsA(anything),
            );
            expect(await pair.replay.pending('desk'), hasLength(1));
            link.close();
            await store.close();
            pair = await link.resume();
          }
        }
        final result = await pair.sync('127.0.0.1', await read() as int);
        expect(result, (sent: rev < 3 ? 1 : 0, received: rev == 1 ? 1 : 0));
        expect(await pair.replay.pending('desk'), isEmpty);
        expect(await pair.replay.calculate(day, 0), await read());
        link.close();
        await store.close();
      }
      await link.unpair();
      expect(vault.data, isNull);
      expect(await read(), 'retired');
      expect(await desktop.exitCode, 0, reason: await errors);
    },
  );
}
