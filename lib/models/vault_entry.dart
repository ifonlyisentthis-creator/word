class VaultEntry {
  VaultEntry({
    required this.id,
    required this.userId,
    required this.title,
    required this.actionType,
    required this.dataType,
    required this.status,
    required this.payloadEncrypted,
    required this.recipientEncrypted,
    required this.dataKeyEncrypted,
    required this.hmacSignature,
    required this.createdAt,
    this.isZeroKnowledge = false,
    this.entryMode = 'standard',
    this.scheduledAt,
    this.graceUntil,
    this.updatedAt,
    this.sentAt,
    this.audioFilePath,
    this.audioDurationSeconds,
    this.lastSentYear,
    this.recurringPendingYear,
  });

  final String id;
  final String userId;
  final String title;
  final VaultActionType actionType;
  final VaultDataType dataType;
  final VaultStatus status;
  final String payloadEncrypted;
  final String? recipientEncrypted;
  final String dataKeyEncrypted;
  final String hmacSignature;
  final bool isZeroKnowledge;
  final String entryMode;
  final DateTime? scheduledAt;
  final DateTime? graceUntil;
  final DateTime createdAt;
  final DateTime? updatedAt;
  final DateTime? sentAt;
  final String? audioFilePath;
  final int? audioDurationSeconds;
  final int? lastSentYear;
  final int? recurringPendingYear;

  bool get isRecurring => entryMode == 'recurring';

  factory VaultEntry.fromMap(Map<String, dynamic> map) {
    return VaultEntry(
      id: map['id'] as String,
      userId: map['user_id'] as String,
      title: (map['title'] as String?)?.trim().isNotEmpty == true
          ? map['title'] as String
          : 'Untitled',
      actionType: VaultActionTypeX.fromString(map['action_type'] as String?),
      dataType: VaultDataTypeX.fromString(map['data_type'] as String?),
      status: VaultStatusX.fromString(map['status'] as String?),
      payloadEncrypted: map['payload_encrypted'] as String,
      recipientEncrypted: map['recipient_email_encrypted'] as String?,
      dataKeyEncrypted: map['data_key_encrypted'] as String,
      hmacSignature: map['hmac_signature'] as String,
      isZeroKnowledge: map['is_zero_knowledge'] as bool? ?? false,
      entryMode: map['entry_mode'] as String? ?? 'standard',
      scheduledAt: map['scheduled_at'] != null
          ? DateTime.parse(map['scheduled_at'] as String)
          : null,
      graceUntil: map['grace_until'] != null
          ? DateTime.parse(map['grace_until'] as String)
          : null,
      createdAt: DateTime.parse(map['created_at'] as String),
      updatedAt: map['updated_at'] != null
          ? DateTime.parse(map['updated_at'] as String)
          : null,
      sentAt: map['sent_at'] != null
          ? DateTime.parse(map['sent_at'] as String)
          : null,
      audioFilePath: map['audio_file_path'] as String?,
      audioDurationSeconds: map['audio_duration_seconds'] as int?,
      lastSentYear: map['last_sent_year'] as int?,
      recurringPendingYear: map['recurring_pending_year'] as int?,
    );
  }

  bool get isEditable => status == VaultStatus.active;
}

enum VaultActionType { send, destroy }

enum VaultDataType { text, audio }

enum VaultStatus { active, sending, sent }

extension VaultActionTypeX on VaultActionType {
  String get value => switch (this) {
        VaultActionType.send => 'send',
        VaultActionType.destroy => 'destroy',
      };

  String get label => switch (this) {
        VaultActionType.send => 'Send',
        VaultActionType.destroy => 'Erase',
      };

  static VaultActionType fromString(String? value) {
    return value == 'destroy' ? VaultActionType.destroy : VaultActionType.send;
  }
}

extension VaultDataTypeX on VaultDataType {
  String get value => this == VaultDataType.audio ? 'audio' : 'text';

  static VaultDataType fromString(String? value) {
    return value == 'audio' ? VaultDataType.audio : VaultDataType.text;
  }
}

extension VaultStatusX on VaultStatus {
  String get value => switch (this) {
        VaultStatus.active => 'active',
        VaultStatus.sending => 'sending',
        VaultStatus.sent => 'sent',
      };

  String get label => switch (this) {
        VaultStatus.active => 'Active',
        VaultStatus.sending => 'Sending',
        VaultStatus.sent => 'Sent',
      };

  static VaultStatus fromString(String? value) {
    return switch (value) {
      'sent' => VaultStatus.sent,
      'sending' => VaultStatus.sending,
      _ => VaultStatus.active,
    };
  }
}

class VaultEntryPayload {
  const VaultEntryPayload({
    this.plaintext,
    this.recipientEmail,
    this.audioFilePath,
    this.audioDurationSeconds,
    this.isZeroKnowledge = false,
  });

  final String? plaintext;
  final String? recipientEmail;
  final String? audioFilePath;
  final int? audioDurationSeconds;
  final bool isZeroKnowledge;
}

class VaultEntryDraft {
  const VaultEntryDraft({
    required this.title,
    required this.plaintext,
    required this.actionType,
    required this.dataType,
    this.recipientEmail,
    this.audioFilePath,
    this.audioDurationSeconds,
    this.isZeroKnowledge = false,
    this.scheduledAt,
    this.entryMode = 'standard',
  });

  final String title;
  final String plaintext;
  final String? recipientEmail;
  final String? audioFilePath;
  final int? audioDurationSeconds;
  final VaultActionType actionType;
  final VaultDataType dataType;
  final bool isZeroKnowledge;
  final DateTime? scheduledAt;
  final String entryMode;
}

/// Keep the original UTC time and use February 28 in non-leap years.
DateTime annualDelivery(DateTime first, int year) {
  final utc = first.toUtc();
  final lastDay = DateTime.utc(year, utc.month + 1, 0).day;
  return DateTime.utc(year, utc.month, utc.day.clamp(1, lastDay), utc.hour,
      utc.minute, utc.second, utc.millisecond, utc.microsecond);
}

/// Use the same UTC anniversary and New Year catch-up as Heartbeat. Only an
/// acknowledged year can move a pending letter into its next cycle.
DateTime nextAnnualDelivery(
  DateTime first,
  int? lastSentYear,
  DateTime now, {
  int? pendingYear,
}) {
  final utc = now.toUtc();
  final earliest = first.toUtc().year;
  final sent = lastSentYear ?? 0;
  if (pendingYear != null && pendingYear >= earliest && pendingYear > sent &&
      pendingYear <= utc.year) {
    return annualDelivery(first, pendingYear);
  }
  if (earliest > utc.year) return first.toUtc();
  if (sent >= utc.year) return annualDelivery(first, sent + 1);
  final next = annualDelivery(first, utc.year);
  if (next.isAfter(utc) && earliest < utc.year && sent < utc.year - 1) {
    final prior = annualDelivery(first, utc.year - 1);
    if (utc.difference(prior) <= const Duration(days: 7)) return prior;
  }
  return next;
}

String deliveryCountdown(DateTime date, DateTime now) {
  final left = date.difference(now);
  if (left <= Duration.zero) return 'Delivery pending';
  if (left.inDays > 0) {
    return '${left.inDays}d ${left.inHours.remainder(24)}h';
  }
  if (left.inHours > 0) return '${left.inHours}h ${left.inMinutes.remainder(60)}m';
  if (left.inMinutes > 0) return '${left.inMinutes}m';
  return 'Less than a minute';
}

/// The calendar selects a UTC date. Default to noon, but never submit a
/// timestamp later than the exact plan limit on the final selectable day.
DateTime capsuleDeliveryDate(DateTime day, DateTime now, int maxDays) {
  final noon = DateTime.utc(day.year, day.month, day.day, 12);
  final limit = now.toUtc().add(Duration(days: maxDays));
  return noon.isAfter(limit) ? limit : noon;
}

String vaultDraftKey(String userId, {required bool scheduled}) =>
    'vault_entry_draft_${userId}_${scheduled ? 'scheduled' : 'vault'}';
