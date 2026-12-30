# Afterword heartbeat

GitHub Actions schedules the worker every 15 minutes in UTC. Each invocation can send real emails and pushes, destroy entries, revoke expired access and remove accounts. Run the unit tests for local development. Use isolated data and test providers for an end to end run.

## Configuration

Install Python 3.12 and run `python -m pip install -r automation/requirements.txt` from the repository root. The separate artwork requirements are only for asset generation.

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

A database claim verifies the owner, entry version, current plan, delivery mode and deadline. The worker authenticates the entry, checks the provider response and commits the claimed batch. Invalid signatures preserve the entry, including destruction requests. The worker retries transient failures and reclaims stale sending locks after 30 minutes. Check provider receipts before intervening in an uncertain acknowledgement. A changed batch or a retry outside the provider's deduplication period may send another copy.

Paid accounts receive the final day email. A delayed run selects the most urgent applicable push. Annual delivery uses the original UTC time, with February 28 in a non-leap year for a February 29 anniversary. Catch-up is limited to the current year.

The webhook and signed-in verification are the primary subscription sources. The worker checks up to 200 records per run, prioritizes pending verifications, and limits background reconciliation to four minutes and the first 13 minutes of a run. A stale free plan with paid audio or recurring entries needs a fresh verification before that content can be removed.

## Operations

Inspect heartbeat_runs after each release. Partial processing, time limits and quota exhaustion return a failing exit status. Alert on missed runs, delivery holds, old pending account deletions, stalled audio_cleanup rows and a growing verification backlog. Logs are bounded and can contain internal IDs. Limit dashboard and workflow log access.

Run `python -m unittest discover automation/tests -v` for the isolated worker suite. Run `python automation/heartbeat.py` only with the intended project, secrets, verified migration and delivery destinations.
