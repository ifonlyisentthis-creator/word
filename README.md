# Afterword

Afterword stores encrypted text and audio. Guardian Vault uses a check-in timer, Time Capsule schedules individual entries, and Forever Letters repeat annually. Depending on the entry, the worker sends a recipient email or destroys the entry.

## Current release

Read [the change report](doc/upgrade_report.md) and [the rollout checklist](doc/release_checklist.md) before updating an existing deployment. The new worker and client require [migration 84](supabase/sql_84_delivery_safety.sql). The historical SQL files overlap and must be reconciled with the deployed schema.

## Components

| Path | Responsibility |
| --- | --- |
| lib, android, ios | Flutter app, device keys, recording, playback, check-ins, purchases and notifications |
| supabase | PostgreSQL policies, transactional RPCs, metadata encryption and subscription verification |
| automation | Python heartbeat, cleanup, tests and static web build |
| web, admin, viewer | Landing page, operator dashboard and recipient viewer |

## Limits

| Plan | Timer in days | Entries | Audio budget |
| --- | --- | --- | --- |
| Free | 30 | 3 | None |
| Pro | 7 to 365 | 20 | 60 seconds |
| Lifetime | 7 to 3650 | 30 | 600 seconds |

Active, sending and retained sent entries count toward the limit. Standard deliveries expire 30 days after the database records delivery. A recurring revision is released after its first acknowledged send. Paid features include recurring delivery and destruction.

The app encrypts content on the device. In standard delivery the worker can unwrap the delivery key and include it in email. With separate key sharing the sender provides the key independently. The recipient viewer decrypts locally. Keep the worker and Edge Function secrets out of the app and static site.

## Development

Use Flutter 3.47.0 to match CI. The package minimum is Flutter 3.44 and Dart 3.12. The iOS target is 15.0. Android uses JDK 17. Use a separate staging project and public client credentials for local development.

```powershell
flutter pub get --enforce-lockfile
flutter run --dart-define=SUPABASE_URL="..." --dart-define=SUPABASE_ANON_KEY="..." --dart-define=REVENUECAT_API_KEY="..." --dart-define=GOOGLE_WEB_CLIENT_ID="..."
```

The optional client settings are REVENUECAT_ENTITLEMENT_ID, SUPABASE_AUTH_REDIRECT_URL and WEB_VIEWER_BASE_URL. See the [worker guide](automation/README.md) for server configuration and the [checklist](doc/release_checklist.md) for test commands.
