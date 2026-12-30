import 'package:afterword/models/vault_entry.dart';
import 'package:afterword/models/vault_overview.dart';
import 'package:afterword/services/vault_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Forever Letters occupy shared slots but never arm either mode', () {
    final overview = VaultOverview.fromRows([
      for (final status in ['active', 'sending', 'sent'])
        {
          'entry_mode': 'recurring',
          'status': status,
          'scheduled_at': '2027-03-01T12:00:00Z',
        },
    ]);
    expect(overview.occupied, 3);
    expect(overview.active, 0);
    expect(overview.sent, 0);
    expect(overview.nextAt, isNull);
    expect(overview.nextCount, 0);
  });

  test('only standard entries contribute to capsule dates and history', () {
    final overview = VaultOverview.fromRows([
      {
        'entry_mode': 'recurring',
        'status': 'active',
        'scheduled_at': '2025-01-01',
      },
      {'entry_mode': 'standard', 'status': 'sending'},
      {'entry_mode': 'standard', 'status': 'sent'},
      {
        'entry_mode': 'standard',
        'status': 'active',
        'scheduled_at': '2028-01-03T14:00:00',
      },
      {
        'entry_mode': 'standard',
        'status': 'active',
        'scheduled_at': '2028-01-03T10:00:00',
      },
      {
        'entry_mode': 'standard',
        'status': 'active',
        'scheduled_at': '2028-01-08T09:00:00',
      },
    ]);
    expect(overview.occupied, 6);
    expect(overview.active, 3);
    expect(overview.sent, 1);
    expect(overview.nextAt, DateTime(2028, 1, 3, 10));
    expect(overview.nextCount, 2);
  });

  test(
    'February 29 deliveries use February 28 without drifting in leap years',
    () {
      final first = DateTime.utc(2024, 2, 29, 12);
      expect(annualDelivery(first, 2027), DateTime.utc(2027, 2, 28, 12));
      expect(annualDelivery(first, 2028), DateTime.utc(2028, 2, 29, 12));
    },
  );

  VaultEntryDraft draft(
    String address, {
    bool recurring = false,
    bool private = false,
  }) => VaultEntryDraft(
    title: 'Letter',
    plaintext: 'Example',
    recipientEmail: address,
    actionType: VaultActionType.send,
    dataType: VaultDataType.text,
    entryMode: recurring ? 'recurring' : 'standard',
    scheduledAt: recurring ? DateTime.utc(2030, 1, 1) : null,
    isZeroKnowledge: private,
  );

  test('accepts one recipient, including plus addressing', () {
    VaultService.validateDraft(draft('someone+tag@example.com'));
  });
  test('rejects ambiguous recipients before encrypting or uploading', () {
    for (final value in [
      '',
      'name@domain',
      'a@b.com,c@d.com',
      'a@b.com\nCc:x',
    ]) {
      expect(
        () => VaultService.validateDraft(draft(value)),
        throwsA(isA<VaultFailure>()),
      );
    }
  });
  test('self managed keys cannot be used for recurring letters', () {
    expect(
      () => VaultService.validateDraft(
        draft('a@b.net', recurring: true, private: true),
      ),
      throwsA(isA<VaultFailure>()),
    );
  });
}
