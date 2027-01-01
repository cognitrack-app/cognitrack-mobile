import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

import '../../account/account_session.dart';
import '../../database/activity_replay.dart';
import '../../database/sqlite_store.dart';
import 'phone_transport.dart';
import 'phone_vault.dart';

String _digest(String s) => hash.sha256.convert(utf8.encode(s)).toString();
bool _id(Object? v) =>
    v is String && RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(v);
bool _generation(Object? v) =>
    v is String && RegExp(r'^[a-f0-9]{32}$').hasMatch(v);

Uint8List _key(Object? value) {
  if (value is! String || value.length != 44) {
    throw const FormatException('Invalid key');
  }
  final Uint8List bytes;
  try {
    bytes = base64Decode(value);
  } on FormatException {
    throw const FormatException('Invalid key');
  }
  if (bytes.length != 32 || base64Encode(bytes) != value) {
    throw const FormatException('Invalid key');
  }
  return bytes;
}

Uint8List _random(int n) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => random.nextInt(256)));
}

typedef _Pending = ({
  Map<String, String> record,
  int expires,
  SecretKey proofKey,
});

/// One per authenticated account store. Only accept an offer and confirmation
/// from the user's trusted in-person exchange, never from a network socket.
class PhoneLink {
  final SQLiteStore _store;
  final PhoneVault _vault;
  final int Function() _nowMs;
  final int Function(String generation) _acknowledged;
  final AccountSession _owner;
  late final String _scope;
  _Pending? _pending;
  static final _busy = <String>{};
  int _lifetime = 0;
  int _epoch = 0;
  PhoneTransport? _transport;

  factory PhoneLink.forAccount(
    SQLiteStore store,
    int Function() nowMs,
    int Function(String generation) acknowledged,
  ) {
    final owner = store.account ?? (throw StateError('No account'));
    return PhoneLink(store, SecurePhoneVault(owner), nowMs, acknowledged);
  }

  PhoneLink(this._store, this._vault, this._nowMs, this._acknowledged)
    : _owner = _store.account ?? (throw StateError('No account')) {
    _owner.requireCurrent();
    if (!_id(_owner.deviceId)) throw StateError('Invalid installation');
    _scope = _digest(jsonEncode(['ct-link-1', _owner.uid, _owner.deviceId]));
  }

  Future<T> _exclusive<T>(Future<T> Function() work) async {
    _owner.requireCurrent();
    if (!_busy.add(_scope)) throw StateError('Pairing operation in progress');
    try {
      return await work();
    } finally {
      _busy.remove(_scope);
    }
  }

  Future<Map<String, String>?> _read() async {
    _owner.requireCurrent();
    final raw = await _vault.read();
    _owner.requireCurrent();
    if (raw == null) return null;
    if (raw.length > 1024) throw StateError('Invalid enrollment');
    final Map<String, String> e;
    try {
      e = Map<String, String>.from(jsonDecode(raw) as Map);
    } catch (_) {
      throw StateError('Invalid device enrollment');
    }
    if (e['scope'] != _scope ||
        !_generation(e['generation']) ||
        !_generation(e['peerGeneration']) ||
        e['generation'] == e['peerGeneration'] ||
        !_id(e['peerId']) ||
        e['peerId'] == _owner.deviceId ||
        !{'pending', 'ready', 'retiring'}.contains(e['phase']) ||
        e['localKey'] == e['pairKey']) {
      throw StateError('Invalid device enrollment');
    }
    _key(e['localKey']);
    _key(e['pairKey']);
    return e;
  }

  Future<void> _save(Map<String, String> e) async {
    final raw = jsonEncode(e);
    _owner.requireCurrent();
    await _vault.write(raw);
    _owner.requireCurrent();
    if (await _vault.read() != raw) throw StateError('Enrollment write failed');
    _owner.requireCurrent();
  }

  void _checkTime(int expiry) {
    final now = _nowMs();
    if (now < 0 || now >= expiry || expiry - now > 120000) {
      throw StateError('Invitation expired');
    }
  }

  void cancel() {
    _epoch++;
    _pending = null;
  }

  Future<String> answerInPerson(String offer) => _exclusive(() async {
    cancel();
    final epoch = _epoch;
    if (await _read() != null) throw StateError('Already enrolled');
    if (offer.length > 512) throw const FormatException('Invalid offer');
    final a = jsonDecode(offer);
    if (a is! List ||
        a.length != 5 ||
        jsonEncode(a) != offer ||
        a[0] != 'ct-link-1' ||
        !_id(a[1]) ||
        a[1] == _owner.deviceId ||
        !_generation(a[2]) ||
        a[4] is! int) {
      throw const FormatException('Invalid offer');
    }
    final expires = a[4] as int;
    _checkTime(expires);
    final publicKey = SimplePublicKey(_key(a[3]), type: KeyPairType.x25519);
    final exchange = X25519();
    final keys = await exchange.newKeyPair();
    final secret = await exchange.sharedSecretKey(
      keyPair: keys,
      remotePublicKey: publicKey,
    );
    if ((await secret.extractBytes()).every((b) => b == 0)) {
      throw const FormatException('Invalid public key');
    }
    final pub = base64Encode((await keys.extractPublicKey()).bytes);
    final generation = _random(
      16,
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final info = jsonEncode([
      'ct-pair-1',
      _digest(_owner.uid),
      offer,
      _owner.deviceId,
      generation,
      pub,
    ]);
    final material = await Hkdf(hmac: Hmac.sha256(), outputLength: 64)
        .deriveKey(
          secretKey: secret,
          nonce: hash.sha256.convert(utf8.encode(offer)).bytes,
          info: utf8.encode(info),
        );
    final bytes = await material.extractBytes();
    final proofKey = SecretKey(bytes.sublist(32));
    final proof = await Hmac.sha256().calculateMac(
      utf8.encode('phone'),
      secretKey: proofKey,
    );
    final answer = jsonEncode([
      'ct-answer-1',
      _owner.deviceId,
      generation,
      pub,
      base64Encode(proof.bytes),
    ]);
    _owner.requireCurrent();
    _checkTime(expires);
    if (epoch != _epoch) throw StateError('Pairing cancelled');
    _pending = (
      record: <String, String>{
        'scope': _scope,
        'generation': generation,
        'localKey': base64Encode(_random(32)),
        'peerId': a[1] as String,
        'peerGeneration': a[2] as String,
        'pairKey': base64Encode(bytes.sublist(0, 32)),
        'phase': 'pending',
      },
      expires: expires,
      proofKey: proofKey,
    );
    return answer;
  });

  Future<void> confirmInPerson(String proof) => _exclusive(() async {
    final p = _pending;
    _pending = null;
    final epoch = _epoch;
    if (p == null || await _read() != null) {
      throw StateError('No pending pairing');
    }
    final expected = await Hmac.sha256().calculateMac(
      utf8.encode('desktop'),
      secretKey: p.proofKey,
    );
    if (expected != Mac(_key(proof)) || epoch != _epoch) {
      throw StateError('Pairing verification failed');
    }
    _checkTime(p.expires);
    await _save(p.record);
    if (epoch != _epoch) throw StateError('Pairing cancelled');
    await _resume();
  });

  Future<PhoneTransport> resume() => _exclusive(_resume);

  Future<PhoneTransport> _resume() async {
    final lifetime = _lifetime;
    final e = await _read();
    if (e == null || e['phase'] == 'retiring') {
      throw StateError('No active enrollment');
    }
    final local = ReplayDevice(
      _owner.deviceId,
      'phone',
      e['generation']!,
      _key(e['localKey']),
    );
    final peer = ReplayDevice(
      e['peerId']!,
      'desktop',
      e['peerGeneration']!,
      _key(e['pairKey']),
    );
    final pending = e['phase'] == 'pending';
    final replay = await _store.openActivityReplay(
      ReplayConfig(
        generation: local.generation,
        key: _key(e['localKey']),
        peers: [peer],
        nowMs: _nowMs,
        isCurrent: () => lifetime == _lifetime && _owner.isCurrent,
        acknowledgedCheckpoint: () => _acknowledged(local.generation),
      ),
      provision: pending,
    );
    if (pending) await _save({...e, 'phase': 'ready'});
    if (lifetime != _lifetime) throw StateError('Closed session');
    _transport?.close();
    return _transport = PhoneTransport(replay, _owner, local, peer);
  }

  void close() {
    _lifetime++;
    cancel();
    _transport?.close();
  }

  Future<void> unpair() => _exclusive(() async {
    close();
    final e = await _read();
    if (e == null) return;
    await _save({...e, 'phase': 'retiring'});
    await _store.retireReplay(e['generation']!);
    _owner.requireCurrent();
    await _vault.remove();
    if (await _read() != null) throw StateError('Enrollment removal failed');
  });
}
