import 'package:supabase_flutter/supabase_flutter.dart';

import 'device_secret_service.dart';

class AccountService {
  AccountService({required this._client, required this._deviceSecretService});

  final SupabaseClient _client;
  final DeviceSecretService _deviceSecretService;

  Future<void> deleteAccount(String userId) async {
    final currentUser = _client.auth.currentUser;
    if (currentUser == null || currentUser.id != userId) {
      throw const AccountServiceFailure(
        'Not authorized to delete this account.',
      );
    }

    // The server commits vault erasure and queues any remaining Storage work.
    // Preserve local recovery material if the transaction fails.
    await _client.rpc('delete_my_account');
    // Best-effort local cleanup — must never mask a successful server deletion.
    try {
      await _deviceSecretService.clearHmacKey(userId: userId);
    } catch (_) {}
    try {
      await _deviceSecretService.clearDeviceWrappingKey(userId: userId);
    } catch (_) {}
    try {
      await _deviceSecretService.clearMnemonic(userId: userId);
    } catch (_) {}
  }
}

class AccountServiceFailure implements Exception {
  const AccountServiceFailure(this.message);

  final String message;
}
