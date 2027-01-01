import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../../account/account_session.dart';

abstract interface class PhoneVault {
  Future<String?> read();
  Future<void> write(String value);
  Future<void> remove();
}

class SecurePhoneVault implements PhoneVault {
  final AccountSession owner;
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      encryptedSharedPreferences: true,
      keyCipherAlgorithm:
          KeyCipherAlgorithm.RSA_ECB_OAEPwithSHA_256andMGF1Padding,
      storageCipherAlgorithm: StorageCipherAlgorithm.AES_GCM_NoPadding,
      sharedPreferencesName: 'cognitrack_peer_v1',
    ),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.unlocked_this_device,
      synchronizable: false,
    ),
  );

  SecurePhoneVault(this.owner);

  String get _slot {
    owner.requireCurrent();
    if (!Platform.isAndroid && !Platform.isIOS) {
      throw UnsupportedError('Device key storage unavailable');
    }
    return 'peer_v1_${owner.storageKey}';
  }

  @override
  Future<String?> read() => _storage.read(key: _slot);
  @override
  Future<void> write(String value) => _storage.write(key: _slot, value: value);
  @override
  Future<void> remove() => _storage.delete(key: _slot);
}
