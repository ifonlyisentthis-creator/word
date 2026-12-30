/// Guardian and Time Capsule share the standard-entry list. Annual letters
/// share only the plan limit and never appear in the next capsule date.
class VaultOverview {
  const VaultOverview({
    this.occupied = 0,
    this.active = 0,
    this.sending = 0,
    this.sent = 0,
    this.nextAt,
    this.nextCreatedAt,
    this.nextCount = 0,
  });

  final int occupied;
  final int active;
  final int sending;
  final int sent;
  final DateTime? nextAt;
  final DateTime? nextCreatedAt;
  final int nextCount;

  factory VaultOverview.fromRows(List<Map<String, dynamic>> rows) {
    var active = 0;
    var sending = 0;
    var sent = 0;
    var nextCount = 0;
    DateTime? next;
    DateTime? created;
    for (final row in rows) {
      if (row['entry_mode'] == 'recurring') continue;
      if (row['status'] == 'sent') sent++;
      if (row['status'] == 'sending') sending++;
      if (row['status'] != 'active') continue;
      active++;
      final date = DateTime.tryParse(
        row['scheduled_at'] as String? ?? '',
      )?.toLocal();
      if (date == null) continue;
      final sameDay =
          next != null &&
          next.year == date.year &&
          next.month == date.month &&
          next.day == date.day;
      if (sameDay) nextCount++;
      if (next == null || date.isBefore(next)) {
        if (!sameDay) nextCount = 1;
        next = date;
        created = DateTime.tryParse(
          row['created_at'] as String? ?? '',
        )?.toLocal();
      }
    }
    return VaultOverview(
      occupied: rows.length,
      active: active,
      sending: sending,
      sent: sent,
      nextAt: next,
      nextCreatedAt: created,
      nextCount: nextCount,
    );
  }
}
