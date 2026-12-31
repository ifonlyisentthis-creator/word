# Afterword heartbeat

GitHub Actions schedules the worker every 15 minutes in UTC. Each invocation can send real emails and pushes, destroy entries, revoke expired access and remove accounts. Run the unit tests for local development. Use isolated data and test providers for an end to end run.

## Configuration

Install Python 3.12 and run `python -m pip install -r automation/requirements.txt` from the repository root.

The optional splash tools use the Flutter project's Dart SDK and locked `image` package. Run `flutter pub get --enforce-lockfile` first. Both `python automation/generate_splash.py` (shield) and `python automation/generate_splash_v2.py` (ring) write `assets/splash_icon.png` by default. Pass a different output path to preview a design without replacing the checked-in asset.

| Setting | Use |
| --- | --- |
| SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY | HTTPS project endpoint and server credentials |
| SERVER_SECRET | Existing server secret shared with metadata-crypto. Changing it without migrating old envelopes can strand existing messages |
| RESEND_API_KEY, RESEND_FROM_EMAIL | Delivery API key and verified sender |
| VIEWER_BASE_URL | HTTPS recipient origin |
| FIREBASE_SERVICE_ACCOUNT_JSON | Push credentials. Missing credentials disable push |
| REVENUECAT_API_SECRET, REVENUECAT_ENTITLEMENT_ID | Subscription reconciliation. Match the entitlement across app, worker and Edge Functions |
| HEARTBEAT_WORKERS | GitHub variable, default 8, allowed range 1 to 16 |
| RESEND_REQUESTS_PER_SECOND | GitHub variable, default 8, allowed range 1 to 50. Reduce this to fit the quota shared with other senders |

Configure REVENUECAT_WEBHOOK_SECRET on the webhook function and at RevenueCat. Use GitHub secrets for service credentials. Only public client keys belong in Flutter. Keep SERVER_SECRET available for disaster recovery.

## Processing

The worker scans profiles by ID in pages of 100, reads active entry summaries, then retrieves encrypted fields for due entries. Each thread has a client and HTTP session. The limiter applies across the process. Run only one scheduled workflow per project.

## Delivery and retries

Apply [migration 86](../supabase/sql_86_timer_and_grace.sql) after 85 before running this worker. Keep the previous worker disabled. Claims check the owner, entry version, plan, mode and deadline. A token prevents another worker from completing an old claim. A bad signature preserves the entry, including a destruction request.

- The 12-hour cooldown applies only to manual Soul Fire check-ins. A transient transport failure, rate limit or retryable provider error allows up to four HTTP attempts in a run with jitter, backoff and short Retry-After delays. A longer wait or exhausted quota defers work to a later run.
- Each message has its own provider request and idempotency key. The key stays stable across retries, including when another recipient fails. Failed sends remain eligible for a subsequent Heartbeat. Investigate persistent provider rejections and signature failures in heartbeat_runs. A provider acknowledgement confirms acceptance for delivery, without proving arrival in the inbox.
- The worker retries database confirmation three times. If these attempts fail after provider acceptance, the worker tries to save delivery_accepted under the original claim. Each run reconciles saved receipts without sending email. Unconfirmed stale claims are eligible for recovery after 30 minutes. When both writes fail or the provider result is unknown, check provider logs promptly. [Resend idempotency keys](https://resend.com/docs/dashboard/emails/idempotency-keys) expire after 24 hours. The worker cannot ensure exactly-once delivery through an outage longer than that window.
- Annual dates use UTC. February 29 falls on February 28 in non-leap years. The stored recurring_pending_year preserves a failed or quota-deferred year until confirmation or a change to the letter or date. If no attempt was recorded, the worker also checks the prior year's anniversary within seven days of its due time. This limits unrequested historical sends after a long outage.
- Paid accounts receive the final day email. A delayed run selects the most urgent applicable push.

The webhook and signed-in verification are the primary subscription sources. The worker checks up to 200 records per run, prioritizes pending verifications, and limits background reconciliation to four minutes and the first 13 minutes of a run. A stale free plan with paid audio or recurring entries needs a fresh verification before that content can be removed.

## Operations

Inspect heartbeat_runs after each release. Partial processing, time limits and quota exhaustion return a failing exit status. Alert on missed runs, delivery holds, old pending account deletions, stalled audio_cleanup rows and a growing verification backlog. Logs are bounded and can contain internal IDs. Limit dashboard and workflow log access.

Run `python -m unittest discover automation/tests -v` for the isolated worker suite. Run `python automation/heartbeat.py` only with the intended project, secrets, verified migration and delivery destinations.
