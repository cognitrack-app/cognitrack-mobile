import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';

const _maxBytes = 5 * 1024 * 1024;

class ReplayDevice {
  final String deviceId;
  final String deviceType;
  final String generation;
  final SecretKey _key;
  final String _fingerprint;

  ReplayDevice(this.deviceId, this.deviceType, this.generation, Uint8List key)
    : _key = SecretKey(Uint8List.fromList(key)),
      _fingerprint = sha256.convert(key).toString() {
    if (key.length != 32 || !RegExp(r'^[0-9a-f]{32}$').hasMatch(generation)) {
      throw const FormatException('Invalid replay enrollment');
    }
  }

  List<String> get _identity => [deviceId, deviceType, generation];
  Map<String, String> get device => {
    'deviceId': deviceId,
    'deviceType': deviceType,
  };
}

/// The account and endpoint context stays local. Each sealed message contains
/// the 12-byte nonce, ciphertext and 16-byte authentication tag.
class ReplayCipher {
  final _aes = AesGcm.with256bits();
  final String _account;
  final List<List<String>> roster;

  ReplayCipher(String uid, List<ReplayDevice> devices)
    : _account = sha256.convert(utf8.encode(uid)).toString(),
      roster = [
        for (final d in devices) [...d._identity, d._fingerprint],
      ] {
    if (devices.map((d) => d._fingerprint).toSet().length != devices.length) {
      throw const FormatException('Replay keys must be distinct');
    }
  }

  Uint8List _context(
    String purpose,
    ReplayDevice from,
    ReplayDevice to,
    Object? metadata,
  ) => utf8.encode(
    jsonEncode([
      'cognitrack-replay-v1',
      _account,
      purpose,
      from._identity,
      to._identity,
      metadata,
    ]),
  );

  Future<Uint8List> seal(
    ReplayDevice key,
    Object? value,
    String purpose,
    ReplayDevice from,
    ReplayDevice to, [
    Object? metadata,
  ]) async {
    final bytes = utf8.encode(jsonEncode(value));
    if (bytes.length > _maxBytes) {
      throw const FormatException('Replay payload too large');
    }
    final box = await _aes.encrypt(
      bytes,
      secretKey: key._key,
      aad: _context(purpose, from, to, metadata),
    );
    return box.concatenation();
  }

  static void checkSize(Uint8List bytes) {
    if (bytes.length < 29 || bytes.length > _maxBytes + 28) {
      throw const FormatException('Invalid replay envelope');
    }
  }

  Future<Object?> open(
    ReplayDevice key,
    Uint8List bytes,
    String purpose,
    ReplayDevice from,
    ReplayDevice to, [
    Object? metadata,
  ]) async {
    checkSize(bytes);
    final box = SecretBox.fromConcatenation(
      bytes,
      nonceLength: 12,
      macLength: 16,
    );
    final data = await _aes.decrypt(
      box,
      secretKey: key._key,
      aad: _context(purpose, from, to, metadata),
    );
    return jsonDecode(utf8.decode(data));
  }
}
