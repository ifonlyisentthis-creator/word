# Afterword 1.1.8+21 release report

## Follow-up changes pending deployment

Run [migration 85](../supabase/sql_85_independent_forever_letters.sql) after 84 to allow Guardian Vault and Time Capsule switches with only Forever Letters. The migration updates functions and triggers without rewriting existing messages. Standard entries continue to block switching while active, sending or retained. Forever Letters share plan capacity but keep their annual delivery dates and do not affect the Guardian timer. The home screen now separates that shared capacity from standard entry counts and the next scheduled delivery.

Then run [migration 86](../supabase/sql_86_timer_and_grace.sql) before deploying the worker. This version expects two new columns on vault_entries. The SQL serializes check-ins and timer changes with delivery claims. It protects grace, respects account deletion and mode changes, and uses the server timestamp for the 12-hour manual check-in cooldown. A genuine timer adjustment starts a new cycle. Retrying an unchanged setting preserves the running timer. Guardian and capsule recipient access expires after at most 720 hours from confirmed delivery. A Forever Letter has no grace period.

The worker keeps a stable retry identity for each entry and annual cycle, including attempts across New Year. If the provider accepted a message but the database did not confirm the write, a saved receipt prevents stale-lock recovery from sending it again. See the [worker guide](../automation/README.md) for recovery limits. The app keeps unconfirmed deliveries visible, refreshes overdue timers and counts, and shows the actual delivery date. Secure drafts now belong to one account and mode. Older unscoped drafts have no verified owner and are left untouched without automatic restoration.

The Ethereal Orb now draws a glass flame, moving light ribbons, orbiting sparks and a gold hold transition. A single animation painter drives the Home view and the customization thumbnail. Idle movement respects reduced motion. Leaving the app or disabling the button interrupts a hold. A completed hold fades back to idle. The outer halo, rising embers and glass highlights use bounded gradients.

![Ethereal Orb in three idle and three hold states](ethereal-orb.png)

## Production changes on 30 December 2026

The release moves from 1.1.7+20 to 1.1.8+21. [Migration 84](../supabase/sql_84_delivery_safety.sql) is applied to the linked AfterWord production project. Skip 84 on this project. The two follow-up migrations above were tested locally and still require deployment. The updated mobile app, web assets, Edge Functions and delivery worker still require deployment. No live messages were sent as part of the tests.

1. Paused GitHub Heartbeat and Keepalive and the separate nightly Supabase cleanup job. Verified zero active delivery locks, a private audio bucket and RLS on every public table.
2. Rehearsed the upgrade twice with rollback. The second rehearsal included the replacement for the legacy nightly cleanup routine. Applied the upgrade and verified its success marker. Retired a duplicate audio trigger under its production name after verifying its replacement was enabled. The migration includes both historical trigger names.
3. Verified the same profile and active-entry counts after the migration. Checked all eight worker functions for service access, blocked client access to privileged worker, subscription and deletion helpers, verified search paths, and confirmed the only anonymously executable security-definer functions are the two viewer operations and the sent-audio check.
4. Restored Keepalive and the nightly cleanup schedule. The nightly job now shares the worker's bounded retention function and queues object removal through the Storage API. It no longer deletes storage metadata directly. The updated worker must drain this queue.

Supabase Security Advisor reported zero errors, 31 warnings and two suggestions after the changes, down from 79 warnings. Thirty warnings cover execution of privileged viewer, account and admin routines. Keep role and ownership checks under regression testing. The remaining warning is disabled leaked-password protection on the Free plan. The checks did not exercise end-to-end user authentication, issue payments, send email or push notifications, or establish a disaster recovery backup.

Follow the [release checklist](release_checklist.md). Preserve the existing SERVER_SECRET. Keep delivery paused through the worker and Edge Function cutover. A push alone does not re-enable a manually disabled schedule.

## Changes that affect users

| Area | Outcome |
| --- | --- |
| Delivery integrity | The worker holds unverifiable messages, including destruction requests. A damaged entry does not stop valid entries for the same user. Investigate alerts using the owner's recovery method before editing or resaving an old entry. |
| Delivery timing | The database checks the current timer, schedule, revision and plan at claim time. A check-in that loses the race with delivery reports a conflict. Annual deliveries use UTC and February 28 in non-leap years. |
| Viewer access | Standard links stop returning content 30 days after recorded delivery, even if cleanup is delayed. A new recurring revision becomes readable only after its first confirmed delivery. |
| Account deletion | Confirmed deletion removes vault data transactionally. If audio is present, the account can remain pending until Storage cleanup completes. The app signs out and clears local recovery data after the database accepts the request. |
| Subscription expiry | Existing policy removes paid audio and recurring entries and limits distant schedules after downgrade. A free record more than 24 hours from verification, or never verified, must be checked again before paid content is removed. Confirm this retention policy on staging. |
| Device support | The updated Firebase plugins require iOS 15. The Android app disables cleartext traffic and OS backup and drops the unused exact alarm permission. |

## Engineering changes

### Flutter and mobile platforms

- Updated dependency constraints, lockfile and SDK floors. Adapted service constructors to current Dart checks. Moved iOS deployment settings to 15.0 in CocoaPods, Xcode and the framework plist. Updated Android Gradle Plugin to 8.13.2, Kotlin to 2.3.21 and the Gradle wrapper to 8.14.9 with a distribution checksum. Updated AndroidX Activity and desugaring. Debug configuration no longer requires release signing files.
- Validate a single recipient, the recurring delivery date, supported actions and key sharing before saving. Check ownership, active state and the original update timestamp when editing. Stop edits to entries being processed. Use unique filenames and disable overwriting encrypted audio. Require a fresh recording when changing the key sharing mode of existing audio.
- Send the encrypted signing key associated with each new signature, check the profile key write, and keep the original key across later device changes. Reuse the same anniversary rule in the app and worker. Check the configured RevenueCat entitlement before granting lifetime features.
- Limit token refresh handling to the active account, reset registration cooldown on account changes, scope push device deletion to the owner and attempt Firebase token revocation on logout. Avoid duplicate foreground alerts on iOS, remove token prefixes from logs and silence Flutter debugPrint outside debug builds.
- Remove the old deletion fallback that could erase local recovery material or partial data when server deletion failed. The app now tells users that audio cleanup may finish separately.
- Move expensive audio processing and backup key derivation off the UI isolate. Serialize concurrent device key creation and reject invalid key sizes. Invalidate stale vault responses after account changes and mutations. Count sent and in-flight entries consistently with the server.
- Cover dialogs and navigation with the session lock, restore the lock on backgrounding and remove the debug bypass. Handle unavailable push and billing services, avoid a forced Google account disconnect at sign-in and show a startup error when initialization fails.
- Check the iOS Firebase configuration before building. The repository still contains placeholders. The Firebase project visible to the signed-in account had a different ID, so no app was rebound to it. See the [iOS setup guide](../ios/IOS_SETUP_README.md).

### PostgreSQL and Supabase

- Narrow inherited execution and table privileges, restrict profile edits and server-managed columns, and require the correct owner and state for vault mutations. Ensure service-only functions and admin operations have explicit permissions and controlled search paths.
- Lock the profile to check simultaneous saves against the 3, 20 and 30 entry limits and the paid 60 and 600 second audio allowances. Restrict upload paths, modes, annual letter behavior, dates and changes to existing audio objects. Reconcile the conflicting historical mode switch functions.
- Introduce versioned claims, transactional completion, check-in conflict handling, history records and bounded expiry cleanup. Recheck claims before committing. Keep the active profile eligible for the remaining valid work after partial delivery. Use one release rule for the public viewer and audio access.
- Keep a signing key per revision. Preserve the current profile key for previously unsnapshotted active entries before key replacement. This cannot recover a legacy key lost before the migration. Keep the original SERVER_SECRET available.
- Queue audio cleanup alongside record removal or replacement. Query unreferenced paths inside PostgreSQL to avoid API truncation. Remove objects through the Storage API. Finalize user and administrator deletion requests after Storage clears. Exclude paid users, admins, returning users, stored keys, devices, vault history and audio from abandoned account cleanup.
- Add indexes for scanning, stale claims, retention, subscription checks, audio references, cleanup and pending account deletion.

### Edge Functions and web

- Authenticate metadata operations against Supabase Auth, limit input to 8 KiB and disable caching. New AES-GCM metadata envelopes bind the encrypted data to the authenticated account. Decryption checks the request proof with Web Crypto and verifies the requested field belongs to an entry the account can read. Preserve support for legacy envelopes.
- Use one entitlement parser for signed-in verification and webhook synchronization. Reject incomplete provider responses. Recheck UUID candidates with RevenueCat and process both sides of transfer events independently. Reduce sensitive error details.
- Remove the external Supabase client script from the viewer. Validate the requested entry ID, release state and key length, decrypt in the browser and limit redirects, caching and referrer exposure.
- Bundle the pinned Supabase client for the dashboard, use per-tab PKCE authentication, address the auth-state race, escape attribute values and use an explicit deletion confirmation. Server-side admin authorization remains authoritative. Publish only the three static site directories and the local client bundle. Add framing, content type, referrer and permission headers.

### Python automation and capacity

- Consolidate standard, scheduled and annual delivery into one implementation. Use deterministic identifiers per message and cycle, validate provider acknowledgements, retry transient requests, distinguish quota exhaustion from throttling, and leave uncertain commits for reconciliation. Protect claims with random tokens. A retry cannot complete a newer worker's claim.
- Verify HMAC before sending or destroying. New signatures cover the entry ID, action, encrypted data key, encrypted payload and encrypted recipient. Check the exact unwrapped delivery key size and recipient address. Escape email fields and avoid logging provider payloads or plaintext secrets.
- Scan active and inactive profiles by stable ID using pages of 100. Load summaries first, retrieve full encrypted data only for due work and re-page when an API response is truncated. Bound concurrency, use thread-local clients and pace outbound email requests. Defaults are eight workers and eight Resend requests per second per process.
- Send the most urgent applicable push after an outage. Preserve pending downgrade notifications for retry. Prioritize stale destructive downgrades during bounded subscription checks and retain the existing plan when provider data is inconclusive.
- Bound diagnostic retention and maintenance batches. Report partial runs as failures, restore output capture after exceptions, and keep the single-workflow concurrency guard. The [worker guide](../automation/README.md) lists configuration and monitoring details.

### Dependencies and CI

- The offline Dart solver changed 32 dependencies, including Firebase, Supabase, authentication, storage, messaging, platform bindings and test packages. Removed the obsolete jwt_decode and retry resolutions. Three newer versions remained outside the resolved constraints. The lockfile retains dart_jsonwebtoken 3.1.1, dbus 0.7.13 and pointycastle 3.9.1. No forced overrides were added.
- Pin the worker to supabase 2.34.3, cryptography 51.0.1, requests 2.34.2 and google-auth 2.63.7. Both splash generators use the existing Dart image 4.9.1 library. The Python entry points no longer need Pillow, which had an unpatched advisory (CVE-2026-137940). Lock the dashboard library at @supabase/supabase-js 2.120.1 and the test database at @electric-sql/pglite 0.6.3.
- Update workflow actions and permissions, avoid retaining checkout credentials in read-only jobs, and add weekly dependency checks across Pub, Gradle, Python, npm and Actions. CI enforces the Flutter lockfile, builds an Android debug APK, runs Python and Node tests, validates dependency consistency, builds the static site and checks Python and npm advisories. Ignore generated caches, environment files and local package directories.

## Verification

| Local check | Result | Coverage boundary |
| --- | --- | --- |
| Dart analysis | No issues in the 12 changed Dart files | Follow-up analysis used recovered local package sources and restored provider and record export lists. The full clean analysis on a connected checkout remains a release check |
| Flutter tests | 88 passed | Compiled all five test files and ran them directly with Flutter's engine tester because the usual runner could not open its local socket |
| Python unit and scenario tests | 107 passed | Python 3.12.14, cached cryptography 50.0.2 and requests 2.32.5, simulated external services and optional client stubs |
| Web and Edge Functions | 4 passed | Node with real Web Crypto, simulated network responses and a minimal viewer DOM |
| PostgreSQL integration | 1 passed | PGlite in memory, representative pre-upgrade tables, selected existing triggers and policies, migrations 84, 85 and 86 each applied twice, role and lifecycle assertions |
| Build and static checks | Passed | Offline npm ci, static web build, JavaScript syntax checks, Ruff on the worker and safety tests, git diff whitespace check |

All 200 automated tests passed across the release and follow-up checks. The PostgreSQL test exercises permissions, signing key changes, mode switches, stale revisions, competing claims, expiry, downgrades, destruction, account cleanup and admin authorization. It covers the legacy cron entry point and production audio trigger name. The competing claims ran in sequence in one database session. The test does not establish lock behavior under concurrent production connections.

### Capacity result

The PostgreSQL integration test also created 5,000 synthetic profiles and 5,000 due entries in an isolated database. It verified 5,000 successful claims and 5,000 completions, then checked all 5,000 profiles and delivery states. These are batch correctness checks in one session. Real concurrent load, device rendering speed and provider throughput remain unmeasured.

The simulation supplied 5,000 due profiles with one message each. It recorded 5,000 distinct accepted delivery identifiers and 5,000 unique successful profile commits using 347 simulated read requests. It exercised the real worker pool, metadata decryption, signature checks, pagination and message preparation. It simulated database calls, provider responses and commit operations and bypassed live request pacing. The read count excludes claims, writes and provider requests.

At eight email requests per second, 5,000 separate one-recipient requests require at least 625 seconds, or 10 minutes 25 seconds, before network delays, retries, warnings or other traffic. A 15-minute interval leaves limited headroom. Check the actual provider limits and run the staging load exercise before promising capacity for thousands of simultaneous users.

## Remaining risks and release gates

- Package registry access was restricted in the local shell. The updated Python pins, full online advisory checks, current registry-wide dependency status and native builds still need connected CI. The local tests do not certify the absence of vulnerabilities.
- Android build verification stopped at Gradle distribution download because services.gradle.org did not resolve. iOS requires macOS, Xcode, the matching Firebase plist and callback scheme. Validate OAuth redirects, billing sandbox, FCM, email deliverability, admin controls and physical device behavior. The isolated tests do not validate inbox receipt.
- Provider acceptance and database commits are separate operations. If both the confirmation and receipt write fail, recheck provider logs. A retry after the provider's 24-hour idempotency window can duplicate mail.
- Monitor missing legacy signing keys, malformed legacy audio paths, pending account deletion and provider outages. If owners cannot recover an original key, preserve their data and investigate. Never bypass validation or roll back to the old worker against v2 messages.
