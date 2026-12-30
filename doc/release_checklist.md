# Afterword rollout checklist

For 1.1.8+21, the linked AfterWord production project already has migration 84. Run [migration 85](../supabase/sql_85_independent_forever_letters.sql) if still pending, followed by [migration 86](../supabase/sql_86_timer_and_grace.sql). Confirm the last result reads `Afterword 86 applied`. Both are replayable. Replaying 84 would restore older checks and delivery functions. See the [upgrade report](upgrade_report.md) for checks performed. Confirm Heartbeat is paused before deploying any client or function that writes v2 data. Keep the existing SERVER_SECRET unchanged.

## Before release

1. Snapshot the database, Storage objects and deployed functions. Verify that the existing SERVER_SECRET is recoverable. Record the current app and worker versions.
2. Compare the deployed schema with the mode and recurrence changes in IMPORTANT/NEW-SQL.txt, the subscription and timer changes, security migration 59, and admin migrations 61 through 65. Some historical files replace the same policies and functions. Avoid replaying the entire archive.
3. Verify that the vault-audio bucket is private. Check for unusual legacy paths, existing sending locks, incomplete metadata and profiles missing signing keys. Rehearse an upgrade with synthetic records, including legacy messages, old clients and two devices.
4. Use a staging Supabase project and isolated provider destinations. Check Flutter credentials, OAuth redirects, Firebase, signed builds, RevenueCat entitlement and webhook secrets, and worker credentials. Review the [worker settings](../automation/README.md).
5. Run the following from the repository root in a clean, connected environment. Run the iOS build on macOS with Xcode and CocoaPods.

```sh
flutter pub get --enforce-lockfile
flutter pub outdated
flutter analyze
flutter test
flutter build apk --debug
flutter build ios --debug --no-codesign
python -m pip install -r automation/requirements.txt
python -m pip check
python -m unittest discover automation/tests -v
python -m pip install pip-audit==2.10.1
python -m pip_audit -r automation/requirements.txt -r automation/requirements-artwork.txt
npm ci --prefix automation --ignore-scripts
npm audit --prefix automation --audit-level=high
node --experimental-strip-types --test automation/database.test.mjs test/web/flows.test.mjs
node automation/build-web.mjs
```

## Deployment order

1. Pause the existing schedule before updating the default branch. Wait for any active worker to finish and reconcile uncertain deliveries. Never run old and new workers together.
2. Apply [sql_84_delivery_safety.sql](../supabase/sql_84_delivery_safety.sql) if missing, then [sql_85_independent_forever_letters.sql](../supabase/sql_85_independent_forever_letters.sql) and [sql_86_timer_and_grace.sql](../supabase/sql_86_timer_and_grace.sql) in order using a database owner with permission to manage policies on storage.objects. Verify RLS, triggers, grants and the PostgREST schema cache.
3. Install the new worker while paused. Deploy metadata-crypto, sync-subscription and verify-subscription with their shared module. Publish the static build through the updated Vercel configuration. Check that the admin client bundle loads from its own origin.
4. Validate the new worker on staging. After CI and release checks pass, confirm the default branch contains the new worker and enable Afterword Heartbeat in GitHub Actions. Check the next scheduled run and heartbeat_runs for delivery holds, duplicate claims and pending cleanup. Release the mobile client last to an internal cohort, then expand gradually.

## Staging acceptance

- With only Forever Letters, switch from Guardian Vault to Time Capsule and back. Verify the annual date and last delivery year stay unchanged, the standard count stays at zero, and the first Guardian entry starts a fresh timer. Confirm a standard active, sending or retained sent entry blocks the switch.
- Validate a manual press one minute before cooldown ends and another at the boundary. Try a check-in from a stale device during grace. Verify the database keeps the expiry unchanged.
- Simulate a failed annual delivery on December 31, a retry in January, an invalid address next to a valid one, and a completed provider request followed by a failed database commit. Confirm that a saved receipt is reconciled without contacting the email provider.
- In Soul Fire, check the picker and home preview, a cancelled press, a full hold, and reduced motion.

- Exercise Google sign-in, logout, device changes, backup restoration, biometric lock, permissions, push refresh and losing connectivity during a save.
- Confirm free, Pro and Lifetime limits. Test purchase, expiration, restore, alias transfer, a provider timeout, a stale free plan and a renewal during cleanup. Verify the actual downgrade policy with the product owner before enabling destructive cleanup.
- Create, edit and delete text and audio. Check the normal and separate key flows, scheduled delivery, February 29, a failed signature, an expired link, wrong keys and an unchanged annual date.
- Race a check-in with a claim, run two claims for one entry, and interrupt the provider response and database commit separately. Inspect delivery IDs before any retry. Exercise quota exhaustion and an outage across warning thresholds.
- Confirm account deletion with and without audio, blocked storage removal, admin and non-admin actions, banning and re-registration. Verify the Auth identity disappears after Storage cleanup. Investigate nonstandard filenames outside the automatic cleanup pattern.
- Use a staging load generator with unique synthetic sessions and provider sandboxes. Ramp up to the expected peak of concurrent check-ins, edits, viewer downloads and due deliveries. Measure p95 and p99 response times, queue age, database connections, lock waits, throttling, errors, duplicates, missing messages and cost. Repeat through a full schedule interval and a recovery cycle.
- Track the age of the oldest active overdue entry, sending lock, pending plan check, account deletion and queued audio object. Investigate if the scan regularly takes longer than 15 minutes or a storage deletion stays pending.

## Recovery

Pause delivery and destructive cleanup on unexpected results. Retain the migration, matching reader and current server secret while investigating. Old workers cannot safely process v2 messages. Reconcile provider receipts and completed claims before retrying. Restore from a verified backup only with a plan to reconcile newer writes, already sent mail and removed objects.
