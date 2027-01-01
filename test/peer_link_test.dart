import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cognitrack_mobile/core/account/account_session.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/sync/peer/phone_link.dart';
import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/peer_vault.dart';

void main() {
  late Directory dir;
  late AccountSession owner;
  late SQLiteStore store;
  late MemoryVault vault;
  late int now;
  PhoneLink link() => PhoneLink(store, vault, () => now, (_) => 0);
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('ct-link-');
    await databaseFactory.setDatabasesPath(dir.path);
    owner = AccountSession(
      uid: 'link-user',
      deviceId: 'phone',
      currentUid: () => 'link-user',
    );
    store = SQLiteStore.forAccount(owner);
    vault = MemoryVault();
    now = DateTime.utc(2026).millisecondsSinceEpoch;
  });
  tearDown(() async {
    await store.close();
    await dir.delete(recursive: true);
  });
  test(
    'reject malformed, expired, self and invalid public inputs before persisting',
    () async {
      final p = link();
      for (final offer in [
        '[]',
        'bad',
        'x' * 800,
        jsonEncode([
          'ct-link-1',
          'desk',
          'a' * 32,
          base64Encode(List.filled(32, 0)),
          now + 120000,
        ]),
        jsonEncode([
          'ct-link-1',
          'desk',
          'a' * 32,
          base64Encode(List.filled(32, 2)),
          now,
        ]),
        jsonEncode([
          'ct-link-1',
          'phone',
          'a' * 32,
          base64Encode(List.filled(32, 2)),
          now + 120000,
        ]),
      ]) {
        await expectLater(p.answerInPerson(offer), throwsA(anything));
      }
      expect(vault.data, isNull);
      await expectLater(p.resume(), throwsStateError);
    },
  );
  Future<({String proof, String key})> answer(
    PhoneLink phone, {
    String uid = 'link-user',
  }) async {
    final alg = X25519();
    final desk = await alg.newKeyPair();
    final offer = jsonEncode([
      'ct-link-1',
      'desk',
      'a' * 32,
      base64Encode((await desk.extractPublicKey()).bytes),
      now + 120000,
    ]);
    final response = await phone.answerInPerson(offer);
    expect(response.contains('link-user'), isFalse);
    final a = List<String>.from(jsonDecode(response) as List);
    final shared = await alg.sharedSecretKey(
      keyPair: desk,
      remotePublicKey: SimplePublicKey(
        base64Decode(a[3]),
        type: KeyPairType.x25519,
      ),
    );
    final material = await Hkdf(hmac: Hmac.sha256(), outputLength: 64)
        .deriveKey(
          secretKey: shared,
          nonce: hash.sha256.convert(utf8.encode(offer)).bytes,
          info: utf8.encode(
            jsonEncode([
              'ct-pair-1',
              hash.sha256.convert(utf8.encode(uid)).toString(),
              offer,
              'phone',
              a[2],
              a[3],
            ]),
          ),
        );
    final bytes = await material.extractBytes();
    final code = hash.Hmac(
      hash.sha256,
      bytes.sublist(32),
    ).convert(utf8.encode('desktop'));
    return (
      proof: base64Encode(code.bytes),
      key: base64Encode(bytes.sublist(0, 32)),
    );
  }

  test(
    'account, confirmation, cancellation and expiry checks precede storage',
    () async {
      final p = link();
      final wrong = await answer(p, uid: 'switched');
      await expectLater(p.confirmInPerson(wrong.proof), throwsStateError);
      final old = await answer(p);
      p.cancel();
      await expectLater(p.confirmInPerson(old.proof), throwsStateError);
      final current = await answer(p);
      now += 120000;
      await expectLater(p.confirmInPerson(current.proof), throwsStateError);
      expect(vault.data, isNull);
      final ok = await answer(p);
      await p.confirmInPerson(ok.proof);
      expect(
        (jsonDecode(vault.data!) as Map<String, dynamic>)['pairKey'],
        ok.key,
      );
      await expectLater(p.confirmInPerson(ok.proof), throwsStateError);
      await expectLater(answer(p), throwsStateError);
    },
  );

  test(
    'recover interrupted activation and retirement without reviving an old pair',
    () async {
      final p = link();
      final reply = await answer(p);
      vault.failActivation = true;
      await expectLater(p.confirmInPerson(reply.proof), throwsStateError);
      final pending = vault.data!;
      vault.failActivation = false;
      final a = link();
      final old = await a.resume();
      final ready = vault.data!;
      expect(await old.replay.checkpoint(), 0);
      vault.failRemoval = true;
      await expectLater(a.unpair(), throwsStateError);
      await expectLater(old.replay.checkpoint(), throwsStateError);
      await expectLater(link().resume(), throwsStateError);
      vault.failRemoval = false;
      await link().unpair();
      expect(vault.data, isNull);
      for (final snapshot in [pending, ready]) {
        vault.data = snapshot;
        await expectLater(link().resume(), throwsStateError);
      }
      vault.data = null;
      final fresh = await answer(a);
      await a.confirmInPerson(fresh.proof);
      expect(fresh.key, isNot(reply.key));
      expect(
        (jsonDecode(vault.data!) as Map<String, dynamic>)['generation'],
        isNot((jsonDecode(ready) as Map<String, dynamic>)['generation']),
      );
      await expectLater(old.replay.checkpoint(), throwsStateError);
    },
  );

  test(
    'untrusted address and false server proof cannot drain pending activity',
    () async {
      final p = link();
      await p.confirmInPerson((await answer(p)).proof);
      final h = await p.resume();
      await h.replay.commit(1, [
        {
          'deviceId': 'phone',
          'deviceType': 'phone',
          'version': 2,
          'revision': 1,
          'window': {'startMs': now, 'endMs': now + 86400000},
          'clockUncertaintyMs': 0,
          'spans': [
            {'state': 'active', 'startMs': now + 100, 'endMs': now + 6100},
          ],
        },
      ]);
      for (final host in [
        'localhost',
        '0.0.0.0',
        '::',
        '172.32.0.1',
        '192.0.2.1',
      ]) {
        await expectLater(h.sync(host, 16543), throwsFormatException);
      }
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final bytes = <int>[];
      final drain = h.sync('127.0.0.1', server.port);
      final failed = expectLater(drain, throwsA(anything));
      final socket = await server.first;
      socket.add(Uint8List(32));
      await for (final chunk in socket) {
        bytes.addAll(chunk);
        if (bytes.length == 65) {
          socket.add(Uint8List(33));
          await socket.flush();
        }
      }
      socket.destroy();
      await failed;
      expect(bytes, hasLength(65));
      expect(await h.replay.pending('desk'), hasLength(1));
      owner.revoke();
      await expectLater(h.replay.checkpoint(), throwsStateError);
      await expectLater(h.sync('127.0.0.1', server.port), throwsStateError);
    },
  );
  test(
    'retire a generation even before the first database transaction',
    () async {
      final p = link();
      final r = await answer(p);
      vault.failAfterWrite = true;
      await expectLater(p.confirmInPerson(r.proof), throwsStateError);
      vault.failAfterWrite = false;
      final old = vault.data!;
      await p.unpair();
      vault.data = old;
      await expectLater(link().resume(), throwsStateError);
    },
  );
  test('close fences old handles and permits a fresh resume', () async {
    final p = link();
    await p.confirmInPerson((await answer(p)).proof);
    final old = await p.resume();
    p.close();
    await expectLater(old.replay.checkpoint(), throwsStateError);
    expect(await (await p.resume()).replay.checkpoint(), 0);
  });
}
