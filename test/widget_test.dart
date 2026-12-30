import 'package:afterword/models/vault_entry.dart';
import 'package:afterword/services/vault_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
