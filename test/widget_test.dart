import 'package:afterword/models/vault_entry.dart';
import 'package:afterword/models/vault_overview.dart';
import 'package:afterword/services/vault_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'the last selectable capsule day stays within the exact plan window',
    () {
      for (final days in [30, 365, 3650]) {
        final now = DateTime.utc(2027, 1, 1, 4);
        final end = now.add(Duration(days: days));
        expect(capsuleDeliveryDate(end, now, days), end);
        expect(
          capsuleDeliveryDate(DateTime(2027, 1, 2), now, days),
          DateTime.utc(2027, 1, 2, 12),
        );
      }
    },
  );

  test('draft storage is separate for each account and delivery mode', () {
    final keys = {
      for (final owner in ['one', 'two'])
        for (final scheduled in [true, false])
          vaultDraftKey(owner, scheduled: scheduled),
    };
    expect(keys.length, 4);
    expect(keys, isNot(contains('vault_entry_draft')));
  });

  test(
    'unconfirmed anniversaries remain due, including across UTC New Year',
    () {
      final first = DateTime.utc(2024, 12, 31, 23, 59);
      final due = DateTime.utc(2026, 12, 31, 23, 59);
      expect(nextAnnualDelivery(first, 2025, due), due);
      expect(nextAnnualDelivery(first, 2025, DateTime.utc(2027, 1, 1)), due);
      expect(
        nextAnnualDelivery(
          first,
          2025,
          DateTime.utc(2027, 2, 5),
          pendingYear: 2026,
        ),
        due,
      );
      expect(
        nextAnnualDelivery(first, 2026, due),
        DateTime.utc(2027, 12, 31, 23, 59),
      );
      expect(nextAnnualDelivery(first, null, DateTime.utc(2023)), first);
    },
  );

  test('leap year reminder waits for the actual annual acknowledgement', () {
    final first = DateTime.utc(2024, 2, 29, 12);
    final due = DateTime.utc(2027, 2, 28, 12);
    expect(
      nextAnnualDelivery(first, 2026, due.add(const Duration(hours: 6))),
      due,
    );
    expect(nextAnnualDelivery(first, 2027, due), DateTime.utc(2028, 2, 29, 12));
  });

  test(
    'countdowns use elapsed time across midnight and the exact deadline',
    () {
      final now = DateTime.utc(2026, 3, 3, 23, 59);
      expect(deliveryCountdown(now, now), 'Delivery pending');
      expect(
        deliveryCountdown(now.add(const Duration(seconds: 15)), now),
        'Less than a minute',
      );
      expect(deliveryCountdown(now.add(const Duration(minutes: 1)), now), '1m');
      expect(
        deliveryCountdown(now.add(const Duration(hours: 1)), now),
        '1h 0m',
      );
      expect(
        deliveryCountdown(now.add(const Duration(hours: 47)), now),
        '1d 23h',
      );
    },
  );

  test(
    'a standard delivery is in progress even after the last active claim',
    () {
      final overview = VaultOverview.fromRows([
        {'entry_mode': 'standard', 'status': 'sending'},
        {'entry_mode': 'recurring', 'status': 'sending'},
      ]);
      expect(overview.sending, 1);
      expect(overview.active, 0);
      expect(overview.occupied, 2);
    },
  );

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
