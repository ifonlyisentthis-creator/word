import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:cryptography/cryptography.dart';
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../models/vault_entry.dart';
import 'crypto_service.dart';
import 'device_secret_service.dart';
import 'server_crypto_service.dart';

class VaultService {
  VaultService({
    required this._client,
    required this._cryptoService,
    required this._serverCryptoService,
    required this._deviceSecretService,
    Uuid? uuid,
  }) : _uuid = uuid ?? const Uuid();

  static const String _audioBucket = 'vault-audio';

  final SupabaseClient _client;
  final CryptoService _cryptoService;
  final ServerCryptoService _serverCryptoService;
  final DeviceSecretService _deviceSecretService;
  final Uuid _uuid;

  /// Refresh the Supabase session if the JWT is expired or about to expire.
  Future<void> _refreshSession() async {
    try {
      final session = _client.auth.currentSession;
      if (session == null) {
        await _client.auth.refreshSession();
        return;
      }
      // Refresh if token expired or within 5 minutes of expiry.
      final expiresAt = session.expiresAt;
      if (expiresAt == null) {
        await _client.auth.refreshSession();
        return;
      }
      final expiresTime = DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000);
      if (expiresTime.isBefore(
        DateTime.now().add(const Duration(minutes: 5)),
      )) {
        await _client.auth.refreshSession();
      }
    } catch (_) {
      // Best-effort; if refresh fails the operation will fail with 401
      // and the caller will show the error.
    }
  }

  Future<List<VaultEntry>> fetchEntries(String userId) async {
    await _refreshSession();
    final response = await _client
        .from('vault_entries')
        .select()
        .eq('user_id', userId)
        .order('created_at', ascending: false);
    return response
        .map<VaultEntry>((entry) => VaultEntry.fromMap(entry))
        .toList();
  }

  Future<VaultEntryPayload> decryptEntry(VaultEntry entry) async {
    final hmacKey = await _deviceSecretService.loadOrCreateHmacKey(
      userId: entry.userId,
    );
    final deviceWrappingKey = await _deviceSecretService
        .loadOrCreateDeviceWrappingKey(userId: entry.userId);

    final dataKey = await _decryptMetadataKey(
      entry.dataKeyEncrypted,
      hmacKey: hmacKey,
      deviceWrappingKey: deviceWrappingKey,
    );
    final plaintext = await _cryptoService.decryptText(
      entry.payloadEncrypted,
      dataKey,
    );
    final recipient = entry.recipientEncrypted == null
        ? null
        : await _decryptMetadataText(
            entry.recipientEncrypted!,
            hmacKey: hmacKey,
            deviceWrappingKey: deviceWrappingKey,
          );
    return VaultEntryPayload(
      plaintext: plaintext,
      recipientEmail: recipient,
      audioFilePath: entry.audioFilePath,
      audioDurationSeconds: entry.audioDurationSeconds,
    );
  }

  Future<VaultEntry> createEntry(String userId, VaultEntryDraft draft) async {
    await _refreshSession();
    validateDraft(draft);
    final normalizedTitle = draft.title.trim().isEmpty
        ? 'Untitled'
        : draft.title.trim();
    final recipient = _normalizeRecipient(draft);
    if (draft.actionType == VaultActionType.send && recipient == null) {
      throw const VaultFailure('Recipient email is required.');
    }

    final isAudio = draft.dataType == VaultDataType.audio;
    final entryId = _uuid.v4();
    final audioFilePath = isAudio
        ? _buildAudioPath(userId: userId, entryId: entryId)
        : null;
    final audioDurationSeconds = isAudio ? draft.audioDurationSeconds : null;
    if (isAudio &&
        (draft.audioFilePath == null || audioDurationSeconds == null)) {
      throw const VaultFailure('Record audio before saving.');
    }

    final dataKey = await _cryptoService.generateDataKey();
    final payloadEncrypted = await _cryptoService.encryptText(
      draft.plaintext.trim(),
      dataKey,
    );
    final hmacKey = await _deviceSecretService.loadOrCreateHmacKey(
      userId: userId,
    );
    final deviceWrappingKey = await _deviceSecretService
        .loadOrCreateDeviceWrappingKey(userId: userId);

    final recipientEncrypted = recipient == null
        ? null
        : await _encryptMetadataText(recipient, deviceWrappingKey);

    // Zero-knowledge mode: only encrypt data key with device key, not server
    final String dataKeyEncrypted;
    if (draft.isZeroKnowledge) {
      final keyBytes = await dataKey.extractBytes();
      final deviceCipher = await _cryptoService.encryptBytes(
        keyBytes,
        deviceWrappingKey,
      );
      dataKeyEncrypted = jsonEncode({
        'v': 1,
        'server': '',
        'device': deviceCipher,
      });
    } else {
      dataKeyEncrypted = await _encryptMetadataKey(dataKey, deviceWrappingKey);
    }

    try {
      if (isAudio && draft.audioFilePath != null && audioFilePath != null) {
        await _uploadEncryptedAudio(
          sourceFilePath: draft.audioFilePath!,
          storagePath: audioFilePath,
          dataKey: dataKey,
        );
      }

      final signingKey = await _ensureProfileHmacKey(userId, hmacKey);
      final signatureMessage = _buildSignatureMessage(
        entryId,
        draft.actionType,
        dataKeyEncrypted,
        payloadEncrypted,
        recipientEncrypted,
      );
      final hmacSignature = await _cryptoService.computeHmac(
        signatureMessage,
        hmacKey,
      );

      final inserted = await _client
          .from('vault_entries')
          .insert({
            'id': entryId,
            'user_id': userId,
            'title': normalizedTitle,
            'action_type': draft.actionType.value,
            'data_type': draft.dataType.value,
            'status': VaultStatus.active.value,
            'payload_encrypted': payloadEncrypted,
            'recipient_email_encrypted': recipientEncrypted,
            'data_key_encrypted': dataKeyEncrypted,
            'hmac_signature': 'v2:$hmacSignature',
            'signing_key_encrypted': signingKey,
            'audio_file_path': audioFilePath,
            'audio_duration_seconds': audioDurationSeconds,
            'is_zero_knowledge': draft.isZeroKnowledge,
            'entry_mode': draft.entryMode,
            if (draft.scheduledAt != null)
              'scheduled_at': draft.scheduledAt!.toUtc().toIso8601String(),
            if (draft.scheduledAt != null && draft.entryMode != 'recurring')
              'grace_until': draft.scheduledAt!
                  .toUtc()
                  .add(const Duration(days: 30))
                  .toIso8601String(),
          })
          .select()
          .single();

      return VaultEntry.fromMap(inserted);
    } on PostgrestException {
      if (audioFilePath != null) {
        try {
          await _deleteAudioFile(audioFilePath);
        } catch (_) {}
      }
      rethrow;
    }
  }

  Future<VaultEntry> updateEntry(
    VaultEntry entry,
    VaultEntryDraft draft,
  ) async {
    await _refreshSession();
    validateDraft(draft);
    final normalizedTitle = draft.title.trim().isEmpty
        ? 'Untitled'
        : draft.title.trim();
    final recipient = _normalizeRecipient(draft);
    if (draft.actionType == VaultActionType.send && recipient == null) {
      throw const VaultFailure('Recipient email is required.');
    }

    final isAudio = draft.dataType == VaultDataType.audio;
    if (entry.updatedAt == null ||
        !entry.isEditable ||
        entry.entryMode != draft.entryMode) {
      throw const VaultFailure('This entry can no longer be edited.');
    }
    final wasAudio = entry.dataType == VaultDataType.audio;
    final hasNewAudio = draft.audioFilePath != null;
    final previousAudioPath = entry.audioFilePath;
    String? audioFilePath = entry.audioFilePath;
    int? audioDurationSeconds = entry.audioDurationSeconds;
    var shouldDeletePreviousAudioAfterUpdate = false;

    final hmacKey = await _deviceSecretService.loadOrCreateHmacKey(
      userId: entry.userId,
    );
    final deviceWrappingKey = await _deviceSecretService
        .loadOrCreateDeviceWrappingKey(userId: entry.userId);

    final SecretKey dataKey;
    final String dataKeyEncrypted;
    if (isAudio) {
      if (hasNewAudio) {
        dataKey = await _cryptoService.generateDataKey();
        if (draft.isZeroKnowledge) {
          final keyBytes = await dataKey.extractBytes();
          final deviceCipher = await _cryptoService.encryptBytes(
            keyBytes,
            deviceWrappingKey,
          );
          dataKeyEncrypted = jsonEncode({
            'v': 1,
            'server': '',
            'device': deviceCipher,
          });
        } else {
          dataKeyEncrypted = await _encryptMetadataKey(
            dataKey,
            deviceWrappingKey,
          );
        }
        final uploadToken = _uuid.v4().replaceAll('-', '');
        audioFilePath = _buildAudioPath(
          userId: entry.userId,
          entryId: '${entry.id}_$uploadToken',
        );
        audioDurationSeconds = draft.audioDurationSeconds;
        if (audioDurationSeconds == null) {
          throw const VaultFailure('Record audio before saving.');
        }
        await _uploadEncryptedAudio(
          sourceFilePath: draft.audioFilePath!,
          storagePath: audioFilePath,
          dataKey: dataKey,
        );
        shouldDeletePreviousAudioAfterUpdate =
            previousAudioPath != null && previousAudioPath != audioFilePath;
      } else {
        if (audioFilePath == null || audioDurationSeconds == null) {
          throw const VaultFailure('Record audio before saving.');
        }
        dataKey = await _decryptMetadataKey(
          entry.dataKeyEncrypted,
          hmacKey: hmacKey,
          deviceWrappingKey: deviceWrappingKey,
        );
        if (entry.isZeroKnowledge != draft.isZeroKnowledge) {
          throw const VaultFailure(
            'Record new audio to change how the security key is shared.',
          );
        }
        dataKeyEncrypted = entry.dataKeyEncrypted;
      }
    } else {
      dataKey = await _cryptoService.generateDataKey();
      if (draft.isZeroKnowledge) {
        final keyBytes = await dataKey.extractBytes();
        final deviceCipher = await _cryptoService.encryptBytes(
          keyBytes,
          deviceWrappingKey,
        );
        dataKeyEncrypted = jsonEncode({
          'v': 1,
          'server': '',
          'device': deviceCipher,
        });
      } else {
        dataKeyEncrypted = await _encryptMetadataKey(
          dataKey,
          deviceWrappingKey,
        );
      }
      shouldDeletePreviousAudioAfterUpdate =
          wasAudio && previousAudioPath != null;
      audioFilePath = null;
      audioDurationSeconds = null;
    }

    final payloadEncrypted = await _cryptoService.encryptText(
      draft.plaintext.trim(),
      dataKey,
    );
    final recipientEncrypted = recipient == null
        ? null
        : await _encryptMetadataText(recipient, deviceWrappingKey);

    final signingKey = await _ensureProfileHmacKey(entry.userId, hmacKey);
    final signatureMessage = _buildSignatureMessage(
      entry.id,
      draft.actionType,
      dataKeyEncrypted,
      payloadEncrypted,
      recipientEncrypted,
    );
    final hmacSignature = await _cryptoService.computeHmac(
      signatureMessage,
      hmacKey,
    );

    try {
      final updated = await _client
          .from('vault_entries')
          .update({
            'title': normalizedTitle,
            'action_type': draft.actionType.value,
            'data_type': draft.dataType.value,
            'payload_encrypted': payloadEncrypted,
            'recipient_email_encrypted': recipientEncrypted,
            'data_key_encrypted': dataKeyEncrypted,
            'hmac_signature': 'v2:$hmacSignature',
            'signing_key_encrypted': signingKey,
            'audio_file_path': audioFilePath,
            'audio_duration_seconds': audioDurationSeconds,
            'is_zero_knowledge': draft.isZeroKnowledge,
            'scheduled_at': draft.scheduledAt?.toUtc().toIso8601String(),
            'grace_until':
                (draft.scheduledAt != null && draft.entryMode != 'recurring')
                ? draft.scheduledAt!
                      .toUtc()
                      .add(const Duration(days: 30))
                      .toIso8601String()
                : null,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          })
          .eq('id', entry.id)
          .eq('user_id', entry.userId)
          .eq('status', VaultStatus.active.value)
          .eq('updated_at', entry.updatedAt!.toUtc().toIso8601String())
          .select()
          .single();

      if (shouldDeletePreviousAudioAfterUpdate && previousAudioPath != null) {
        try {
          await _deleteAudioFile(previousAudioPath);
        } catch (_) {}
      }

      return VaultEntry.fromMap(updated);
    } on PostgrestException {
      if (hasNewAudio &&
          audioFilePath != null &&
          audioFilePath != previousAudioPath) {
        try {
          await _deleteAudioFile(audioFilePath);
        } catch (_) {}
      }
      rethrow;
    }
  }

  Future<void> deleteEntry(VaultEntry entry) async {
    await _refreshSession();
    await _client
        .from('vault_entries')
        .delete()
        .eq('id', entry.id)
        .eq('user_id', entry.userId)
        .neq('status', VaultStatus.sending.value)
        .select('id')
        .single();
    if (entry.dataType == VaultDataType.audio && entry.audioFilePath != null) {
      try {
        await _deleteAudioFile(entry.audioFilePath!);
      } catch (_) {}
    }
  }

  Future<String> downloadAudio(VaultEntry entry) async {
    await _refreshSession();
    final audioPath = entry.audioFilePath;
    if (audioPath == null) {
      throw const VaultFailure('Audio file missing.');
    }
    final encryptedBytes = await _client.storage
        .from(_audioBucket)
        .download(audioPath);
    final hmacKey = await _deviceSecretService.loadOrCreateHmacKey(
      userId: entry.userId,
    );
    final deviceWrappingKey = await _deviceSecretService
        .loadOrCreateDeviceWrappingKey(userId: entry.userId);
    final dataKey = await _decryptMetadataKey(
      entry.dataKeyEncrypted,
      hmacKey: hmacKey,
      deviceWrappingKey: deviceWrappingKey,
    );
    final audioBytes = await Isolate.run(
      () => CryptoService().decryptBytes(utf8.decode(encryptedBytes), dataKey),
    );
    final directory = await getTemporaryDirectory();
    final file = File('${directory.path}/afterword_play_${_uuid.v4()}.m4a');
    await file.writeAsBytes(audioBytes, flush: true);
    return file.path;
  }

  Future<String> _ensureProfileHmacKey(String userId, SecretKey hmacKey) async {
    // The DB stores the encrypted signing key alongside each revision.
    final encrypted = await _serverCryptoService.encryptKey(hmacKey);
    await _client
        .from('profiles')
        .update({'hmac_key_encrypted': encrypted})
        .eq('id', userId);

    // SAFETY: Verify the write actually persisted. If this is null,
    // the heartbeat will be unable to verify HMAC signatures.
    final verify = await _client
        .from('profiles')
        .select('hmac_key_encrypted')
        .eq('id', userId)
        .maybeSingle();
    if (verify == null || verify['hmac_key_encrypted'] != encrypted) {
      throw const VaultFailure(
        'Failed to store encryption key. Please try again.',
      );
    }
    return encrypted;
  }

  Future<String> _encryptMetadataText(
    String plaintext,
    SecretKey deviceWrappingKey,
  ) async {
    final serverCipher = await _serverCryptoService.encryptText(plaintext);
    final deviceCipher = await _cryptoService.encryptText(
      plaintext,
      deviceWrappingKey,
    );
    return jsonEncode({'v': 1, 'server': serverCipher, 'device': deviceCipher});
  }

  Future<String> _decryptMetadataText(
    String encrypted, {
    required SecretKey hmacKey,
    required SecretKey deviceWrappingKey,
  }) async {
    final envelope = _tryDecodeEnvelope(encrypted);
    if (envelope != null) {
      final deviceCipher = envelope['device'];
      if (deviceCipher is String && deviceCipher.isNotEmpty) {
        return _cryptoService.decryptText(deviceCipher, deviceWrappingKey);
      }

      final serverCipher = envelope['server'];
      if (serverCipher is String && serverCipher.isNotEmpty) {
        final proof = await _cryptoService.computeHmac(serverCipher, hmacKey);
        return _serverCryptoService.decryptText(serverCipher, proofB64: proof);
      }
    }

    final proof = await _cryptoService.computeHmac(encrypted, hmacKey);
    return _serverCryptoService.decryptText(encrypted, proofB64: proof);
  }

  Future<String> _encryptMetadataKey(
    SecretKey key,
    SecretKey deviceWrappingKey,
  ) async {
    final bytes = await key.extractBytes();
    final serverCipher = await _serverCryptoService.encryptBytes(bytes);
    final deviceCipher = await _cryptoService.encryptBytes(
      bytes,
      deviceWrappingKey,
    );
    return jsonEncode({'v': 1, 'server': serverCipher, 'device': deviceCipher});
  }

  Future<SecretKey> _decryptMetadataKey(
    String encrypted, {
    required SecretKey hmacKey,
    required SecretKey deviceWrappingKey,
  }) async {
    final envelope = _tryDecodeEnvelope(encrypted);
    if (envelope != null) {
      final deviceCipher = envelope['device'];
      if (deviceCipher is String && deviceCipher.isNotEmpty) {
        return _cryptoService.decryptKey(deviceCipher, deviceWrappingKey);
      }
      final serverCipher = envelope['server'];
      if (serverCipher is String && serverCipher.isNotEmpty) {
        final proof = await _cryptoService.computeHmac(serverCipher, hmacKey);
        final bytes = await _serverCryptoService.decryptBytes(
          serverCipher,
          proofB64: proof,
        );
        return SecretKey(bytes);
      }
    }

    final proof = await _cryptoService.computeHmac(encrypted, hmacKey);
    final bytes = await _serverCryptoService.decryptBytes(
      encrypted,
      proofB64: proof,
    );
    return SecretKey(bytes);
  }

  Map<String, dynamic>? _tryDecodeEnvelope(String value) {
    try {
      final decoded = jsonDecode(value);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  String _buildSignatureMessage(
    String id,
    VaultActionType action,
    String encryptedKey,
    String payloadEncrypted,
    String? recipientEncrypted,
  ) {
    return 'v2|$id|${action.value}|$encryptedKey|$payloadEncrypted|${recipientEncrypted ?? ''}';
  }

  String _buildAudioPath({required String userId, required String entryId}) {
    return '$userId/$entryId.enc';
  }

  Future<void> _uploadEncryptedAudio({
    required String sourceFilePath,
    required String storagePath,
    required SecretKey dataKey,
  }) async {
    await _refreshSession();
    final encryptedBytes = await Isolate.run(() async {
      final bytes = await File(sourceFilePath).readAsBytes();
      final encrypted = await CryptoService().encryptBytes(bytes, dataKey);
      return utf8.encode(encrypted);
    });
    await _client.storage
        .from(_audioBucket)
        .uploadBinary(
          storagePath,
          encryptedBytes,
          fileOptions: const FileOptions(
            upsert: false,
            contentType: 'application/octet-stream',
          ),
        );
  }

  Future<void> _deleteAudioFile(String path) async {
    await _refreshSession();
    await _client.storage.from(_audioBucket).remove([path]);
  }

  static void validateDraft(VaultEntryDraft draft) {
    if (draft.entryMode == 'recurring' &&
        (draft.scheduledAt == null ||
            draft.isZeroKnowledge ||
            draft.actionType != VaultActionType.send)) {
      throw const VaultFailure(
        'Forever Letters need a delivery date and a shared key.',
      );
    }
    if (draft.actionType == VaultActionType.send) {
      final address = draft.recipientEmail?.trim() ?? '';
      if (address.length > 254 ||
          !RegExp(
            r'^[^@\s<>,;]+@[^@\s<>,;]+\.[^@\s<>,;]+$',
          ).hasMatch(address)) {
        throw const VaultFailure('Enter one valid recipient email address.');
      }
    }
  }

  String? _normalizeRecipient(VaultEntryDraft draft) {
    final raw = draft.recipientEmail?.trim();
    if (raw == null || raw.isEmpty) {
      return null;
    }
    return raw;
  }

  /// Get the raw base64 security key for a ZK entry so the user can copy it.
  Future<String> getSecurityKeyBase64(VaultEntry entry) async {
    final hmacKey = await _deviceSecretService.loadOrCreateHmacKey(
      userId: entry.userId,
    );
    final deviceWrappingKey = await _deviceSecretService
        .loadOrCreateDeviceWrappingKey(userId: entry.userId);
    final dataKey = await _decryptMetadataKey(
      entry.dataKeyEncrypted,
      hmacKey: hmacKey,
      deviceWrappingKey: deviceWrappingKey,
    );
    final keyBytes = await dataKey.extractBytes();
    return base64Encode(keyBytes);
  }
}

class VaultFailure implements Exception {
  const VaultFailure(this.message);

  final String message;
}
