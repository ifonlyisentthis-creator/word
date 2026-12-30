import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

abstract class KeyMaterialStore {
  Future<SecretKey> loadOrCreateHmacKey({required String userId});
  Future<void> storeHmacKey({required String userId, required List<int> bytes});

  Future<SecretKey> loadOrCreateDeviceWrappingKey({required String userId});
  Future<void> storeDeviceWrappingKey({
    required String userId,
    required List<int> bytes,
  });

  Future<String?> readMnemonic({required String userId});
  Future<void> storeMnemonic({
    required String userId,
    required String mnemonic,
  });
}

class DeviceSecretService implements KeyMaterialStore {
  DeviceSecretService({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  // Legacy single-slot keys (pre per-account migration)
  static const String _legacyHmacKey = 'afterword_hmac_key';
  static const String _legacyDeviceKey = 'afterword_device_wrap_v1';

  final FlutterSecureStorage _storage;

  String _hmacKeyFor(String userId) => 'afterword_hmac_key_$userId';
  String _deviceKeyFor(String userId) => 'afterword_device_wrap_v1_$userId';

  // Controllers may ask for the same previously absent key concurrently.
  static Future<void> _tail = Future<void>.value();

  static Future<T> _exclusive<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _save(String slot, List<int> bytes) async {
    if (bytes.length != 32) throw const FormatException('Invalid device key.');
    await _storage.write(key: slot, value: base64.encode(bytes));
  }

  Future<SecretKey> _getKey(String slot, String legacySlot) =>
      _exclusive(() async {
        final stored = await _storage.read(key: slot);
        final legacy = stored == null
            ? await _storage.read(key: legacySlot)
            : null;
        final encoded = stored ?? legacy;
        if (encoded != null) {
          final bytes = base64.decode(encoded);
          if (bytes.length != 32) {
            throw const FormatException('Invalid device key.');
          }
          if (legacy != null) {
            await _save(slot, bytes);
            await _storage.delete(key: legacySlot);
          }
          return SecretKey(bytes);
        }
        final key = SecretKeyData.random(length: 32);
        await _save(slot, await key.extractBytes());
        return key;
      });

  @override
  Future<SecretKey> loadOrCreateHmacKey({required String userId}) =>
      _getKey(_hmacKeyFor(userId), _legacyHmacKey);

  @override
  Future<void> storeHmacKey({
    required String userId,
    required List<int> bytes,
  }) => _exclusive(() => _save(_hmacKeyFor(userId), bytes));

  Future<void> clearHmacKey({required String userId}) =>
      _exclusive(() => _storage.delete(key: _hmacKeyFor(userId)));

  @override
  Future<SecretKey> loadOrCreateDeviceWrappingKey({required String userId}) =>
      _getKey(_deviceKeyFor(userId), _legacyDeviceKey);

  @override
  Future<void> storeDeviceWrappingKey({
    required String userId,
    required List<int> bytes,
  }) => _exclusive(() => _save(_deviceKeyFor(userId), bytes));

  Future<void> clearDeviceWrappingKey({required String userId}) =>
      _exclusive(() => _storage.delete(key: _deviceKeyFor(userId)));

  static const String _mnemonicPrefix = 'afterword_recovery_phrase';
  String _mnemonicKeyFor(String userId) => '${_mnemonicPrefix}_$userId';

  @override
  Future<String?> readMnemonic({required String userId}) async {
    return _storage.read(key: _mnemonicKeyFor(userId));
  }

  @override
  Future<void> storeMnemonic({
    required String userId,
    required String mnemonic,
  }) async {
    await _storage.write(key: _mnemonicKeyFor(userId), value: mnemonic);
  }

  Future<void> clearMnemonic({required String userId}) async {
    await _storage.delete(key: _mnemonicKeyFor(userId));
  }
}
