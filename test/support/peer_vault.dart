import 'dart:convert';

import 'package:cognitrack_mobile/core/sync/peer/phone_vault.dart';

class MemoryVault implements PhoneVault {
  String? data;
  bool failRemoval = false;
  bool failAfterWrite = false;
  bool failActivation = false;
  @override
  Future<String?> read() async => data;
  @override
  Future<void> write(String value) async {
    if (failActivation &&
        (jsonDecode(value) as Map<String, dynamic>)['phase'] == 'ready') {
      throw StateError('interrupted');
    }
    data = value;
    if (failAfterWrite) throw StateError('interrupted');
  }

  @override
  Future<void> remove() async {
    if (failRemoval) throw StateError('locked');
    data = null;
  }
}
