"""Offline protocol tests. Never create real provider clients or use account data."""

import base64
import contextlib
import hashlib
import io
import json
import os
import sys
import threading
import time
import unittest
from datetime import datetime, timezone
from types import SimpleNamespace
from unittest.mock import Mock, patch

from test_heartbeat import heartbeat as hb, _DummyResponse

NOW = datetime(2027, 2, 28, 12, tzinfo=timezone.utc)
SECRET = "fixture secret"


def wrap(value, uid):
    nonce = os.urandom(12)
    encrypted = hb.AESGCM(hashlib.sha256(SECRET.encode()).digest()).encrypt(
        nonce, value, f"afterword:v2:{uid}".encode()
    )
    return "v2:" + ".".join(
        base64.b64encode(part).decode()
        for part in (nonce, encrypted[:-16], encrypted[-16:])
    )


def fixture(uid, mode="standard"):
    key = b"s" * 32
    profile = dict(
        id=uid,
        sender_name="Example",
        status="active",
        app_mode="vault",
        timer_days=30,
        last_check_in="2020-01-01T00:00:00Z",
        subscription_status="pro",
        hmac_key_encrypted="rotated",
    )
    eid = "e" + uid
    address = wrap(b"test@example.invalid", uid)
    data_key = wrap(b"k" * 32, uid)
    signature = hb.compute_hmac_signature(
        f"v2|{eid}|send|{data_key}|payload|{address}", key
    )
    entry = dict(
        id=eid,
        user_id=uid,
        action_type="send",
        data_type="text",
        entry_mode=mode,
        status="active",
        updated_at="2025-01-01T00:00:00Z",
        payload_encrypted="payload",
        signing_key_encrypted=wrap(key, uid),
        recipient_email_encrypted=address,
        data_key_encrypted=data_key,
        hmac_signature="v2:" + signature,
        scheduled_at="2024-02-29T12:00:00Z" if mode == "recurring" else None,
    )
    return profile, entry


class SafetyTests(unittest.TestCase):
    def setUp(self):
        hb._reset_metrics()
        hb._resend_quota_exhausted = False

    def test_storage_failure_preserves_cleanup_queue(self):
        db = Mock()
        db.rpc.return_value.execute.return_value.data = [{"path": "user/item.enc"}]
        db.storage.from_.return_value.remove.side_effect = TimeoutError()
        with self.assertRaises(TimeoutError):
            hb._drain_audio_cleanup(db)
        db.table.assert_not_called()

    def test_pending_account_deletion_stops_processing(self):
        profile, entry = fixture("alice")
        profile["deletion_requested_at"] = NOW.isoformat()
        db = Mock()
        hb._process_profile(
            db,
            profile,
            [entry],
            NOW,
            SECRET,
            "mock",
            "from@example.invalid",
            "https://example.invalid",
            None,
        )
        self.assertFalse(db.mock_calls)

    def test_inconclusive_plan_does_not_block_next_account(self):
        db = Mock()
        query = db.table.return_value.select.return_value.or_.return_value
        query.order.return_value = query
        query.limit.return_value.execute.return_value.data = [
            dict(id=u, rc_pending=True, rc_checked_at=None, updated_at="version")
            for u in ["first", "second"]
        ]
        with (
            patch.object(
                hb, "verify_subscription_with_revenuecat", side_effect=[None, "pro"]
            ),
            patch.object(hb.time, "sleep"),
        ):
            hb._reconcile_subscriptions(db, "mock", time.monotonic() + 5)
        db.rpc.assert_called_once_with(
            "heartbeat_record_plan",
            {"p_user": "second", "p_version": "version", "p_status": "pro"},
        )

    def test_recurrence_respects_time_year_leap_day_and_catchup(self):
        e = {"entry_mode": "recurring", "scheduled_at": "2024-02-29T12:00:00Z"}
        self.assertFalse(hb._is_due(e, "recurring", NOW.replace(hour=11)))
        self.assertTrue(hb._is_due(e, "recurring", NOW))
        self.assertTrue(hb._is_due(e, "recurring", NOW.replace(month=3)))
        self.assertFalse(hb._is_due(e, "recurring", NOW.replace(year=2028)))
        self.assertFalse(hb._is_due({**e, "last_sent_year": 2027}, "recurring", NOW))
        self.assertFalse(hb._is_due(e, "scheduled", NOW))
        self.assertFalse(hb._is_due(e, "vault", NOW))

    def test_delivery_metadata_is_bound_to_user_and_revision(self):
        p, e = fixture("alice")
        self.assertEqual(
            hb._prepare_email(e, p, {}, SECRET, "https://example.invalid", "a@b.co")[
                "to"
            ],
            ["test@example.invalid"],
        )
        with self.assertRaises(Exception):
            hb.decrypt_with_server_secret(e["data_key_encrypted"], SECRET, "bob")
        for field in (
            "action_type",
            "id",
            "payload_encrypted",
            "data_key_encrypted",
            "recipient_email_encrypted",
        ):
            with self.subTest(field=field), self.assertRaises(ValueError):
                hb._prepare_email(
                    {**e, field: "modified"},
                    p,
                    {},
                    SECRET,
                    "https://example.invalid",
                    "a@b.co",
                )

    def test_partial_ack_and_redirection_never_count_as_delivery(self):
        for code, body in [
            (200, {}),
            (200, {"data": [{"id": "1"}]}),
            (200, {"data": [{"id": "1"}, {"id": "1"}]}),
            (307, {}),
        ]:
            with (
                self.subTest(code=code, body=body),
                patch.object(
                    hb,
                    "_post_json_with_retries",
                    return_value=_DummyResponse(code, json.dumps(body)),
                ),
                self.assertRaises(RuntimeError),
            ):
                hb.send_batch_emails("fixture", [{}, {}])

    def test_rate_limit_is_distinct_from_quota(self):
        self.assertFalse(
            hb._mark_resend_quota_exhausted(
                _DummyResponse(429, '{"name":"rate_limit_exceeded"}')
            )
        )
        self.assertFalse(hb._resend_quota_exhausted)
        self.assertTrue(
            hb._mark_resend_quota_exhausted(
                _DummyResponse(429, '{"name":"daily_quota_exceeded"}')
            )
        )

    def test_retry_after_and_stable_request_id(self):
        session = Mock()
        first = _DummyResponse(429, '{"name":"rate_limit_exceeded"}')
        first.headers = {"Retry-After": "7"}
        session.post.side_effect = [first, _DummyResponse(200, '{"id":"ok"}')]
        with (
            patch.object(hb, "_get_http_session", return_value=session),
            patch.object(hb.time, "sleep") as wait,
        ):
            hb._post_json_with_retries(
                "https://api.resend.com/emails",
                headers={},
                payload={},
                idempotency_key="test",
            )
        wait.assert_any_call(7)
        for call in session.post.call_args_list:
            self.assertEqual(call.kwargs["headers"]["Idempotency-Key"], "test")
            self.assertFalse(call.kwargs["allow_redirects"])

    def test_corrupt_entry_cannot_erase_or_block_next_entry(self):
        p, e = fixture("test")
        bad = {**e, "id": "wrong", "action_type": "destroy"}
        with (
            patch.object(hb, "claim_entry_for_sending", return_value=True),
            patch.object(hb, "release_entry_lock") as release,
            patch.object(hb, "send_batch_emails") as send,
            patch.object(hb, "mark_entries_complete") as mark,
        ):
            self.assertEqual(
                hb.process_expired_entries(
                    Mock(),
                    p,
                    [bad, e],
                    SECRET,
                    "k",
                    "from@x.co",
                    "https://v.invalid",
                    None,
                    NOW,
                ),
                (True, 1),
            )
        release.assert_called_once()
        send.assert_called_once()
        mark.assert_called_once()
        self.assertEqual(mark.call_args.args[2], [e["id"]])

    def test_all_modes_commit_only_after_provider_ack(self):
        for kind in ("vault", "scheduled", "recurring"):
            p, e = fixture("test", "recurring" if kind == "recurring" else "standard")
            if kind != "vault":
                e["scheduled_at"] = "2024-02-29T12:00:00Z"
            with (
                patch.object(hb, "claim_entry_for_sending", return_value=True),
                patch.object(hb, "release_entry_lock") as release,
                patch.object(
                    hb, "send_batch_emails", side_effect=[RuntimeError(), [{"id": "1"}]]
                ) as send,
                patch.object(hb, "mark_entries_complete") as mark,
            ):
                args = (
                    Mock(),
                    p,
                    [e],
                    SECRET,
                    "k",
                    "from@x.co",
                    "https://v.invalid",
                    NOW,
                    kind,
                )
                self.assertEqual(hb._deliver(*args), 0)
                mark.assert_not_called()
                release.assert_called_once()
                self.assertEqual(hb._deliver(*args), 1)
                self.assertEqual(mark.call_args.args[4:], (kind, 2027))
                self.assertEqual(
                    send.call_args_list[0].kwargs, send.call_args_list[1].kwargs
                )

    def test_db_failure_does_not_release_accepted_batch_or_notify_success(self):
        p, e = fixture("test")
        with (
            patch.object(hb, "claim_entry_for_sending", return_value=True),
            patch.object(hb, "release_entry_lock") as release,
            patch.object(hb, "send_batch_emails"),
            patch.object(hb, "mark_entries_complete", side_effect=RuntimeError()),
            patch.object(hb, "send_executed_push") as push,
        ):
            self.assertEqual(
                hb._deliver(
                    Mock(),
                    p,
                    [e],
                    SECRET,
                    "k",
                    "a@x.co",
                    "https://v.invalid",
                    NOW,
                    "vault",
                    {"a": 1},
                ),
                0,
            )
        release.assert_not_called()
        push.assert_not_called()
        self.assertEqual(hb._metrics["entries_delivered"], 0)
        self.assertTrue(hb._metrics["errors"])

    def test_fatal_run_restores_stdout(self):
        original = sys.stdout
        with (
            patch.object(hb, "_run", side_effect=RuntimeError()),
            self.assertRaises(RuntimeError),
        ):
            hb.main()
        self.assertIs(original, sys.stdout)

    def test_failed_downgrade_compare_and_set_sends_nothing(self):
        client = Mock()
        client.rpc.return_value.execute.return_value.data = False
        p = dict(
            id="test", updated_at="stale", timer_days=60, email="user@example.invalid"
        )
        with patch.object(hb, "send_email") as send:
            self.assertTrue(
                hb.handle_subscription_downgrade(client, p, [], "rk", "from@x.co", NOW)
            )
        send.assert_not_called()

    def test_failed_new_year_delivery_keeps_cycle_and_key(self):
        p, e = fixture("year", "recurring")
        e["scheduled_at"] = "2026-12-31T23:59:59Z"
        due = hb.parse_iso(e["scheduled_at"])
        jan = hb.parse_iso("2027-01-01T00:05:00Z")
        self.assertEqual(hb._annual_cycle(e, jan), 2026)
        self.assertIsNone(hb._annual_cycle({**e, "last_sent_year": 2026}, jan))
        self.assertIsNone(hb._annual_cycle(e, NOW))
        with (
            patch.object(hb, "claim_entry_for_sending", return_value=True),
            patch.object(hb, "release_entry_lock"),
            patch.object(hb, "send_batch_emails", side_effect=[TimeoutError(), [{"id": "ok"}]]) as send,
            patch.object(hb, "mark_entries_complete") as mark,
        ):
            args = (Mock(), p, [e], SECRET, "key", "from@x.co", "https://v.invalid")
            self.assertEqual(hb._deliver(*args, due, "recurring"), 0)
            e["recurring_pending_year"] = 2026
            self.assertEqual(hb._deliver(*args, NOW, "recurring"), 1)
            self.assertEqual(send.call_args_list[0].kwargs, send.call_args_list[1].kwargs)
            self.assertEqual(mark.call_args.args[-1], 2026)

    def test_annual_is_independent_during_guardian_grace(self):
        p, e = fixture("grace", "recurring")
        p["status"] = "inactive"
        with (
            patch.object(hb, "claim_entry_for_sending", return_value=True),
            patch.object(hb, "send_batch_emails") as send,
            patch.object(hb, "mark_entries_complete") as mark,
        ):
            hb._process_profile(Mock(), p, [e], NOW, SECRET, "k", "f@x.co", "https://v.invalid", None)
            send.assert_called_once()
            self.assertEqual(mark.call_args.args[-2:], ("recurring", 2027))

    def test_new_recipient_cannot_change_retry_identity(self):
        p, first = fixture("group")
        second = {**first, "id": "second"}
        with (
            patch.object(hb, "claim_entry_for_sending", return_value=True),
            patch.object(hb, "release_entry_lock") as release,
            patch.object(hb, "_prepare_email", return_value={"to": ["user@example.invalid"]}),
            patch.object(hb, "send_batch_emails", side_effect=[TimeoutError(), None, None]) as send,
            patch.object(hb, "mark_entries_complete") as mark,
        ):
            args = (SECRET, "key", "a@b.co", "https://v.invalid", NOW, "vault")
            self.assertEqual(hb._deliver(Mock(), p, [first, second], *args), 1)
            self.assertEqual(mark.call_args.args[2], ["second"])
            self.assertEqual(hb._deliver(Mock(), p, [first], *args), 1)
            keys = [c.kwargs["idempotency_key"] for c in send.call_args_list]
            self.assertEqual(keys[0], keys[2])
            self.assertNotEqual(keys[0], keys[1])
            release.assert_called_once()

    def test_commit_retries_even_when_verification_read_times_out(self):
        db = Mock()
        db.rpc.return_value.execute.side_effect = [TimeoutError(), SimpleNamespace(data=True)]
        db.table.side_effect = TimeoutError()
        with patch.object(hb.time, "sleep"):
            hb.mark_entries_complete(db, "user", ["entry"], "claim", "vault", 2027)
        self.assertEqual(db.rpc.call_count, 2)

    def test_reconcile_never_resends_a_saved_receipt(self):
        db = Mock()
        query = db.table.return_value.select.return_value.eq.return_value.eq.return_value.order.return_value.limit.return_value
        query.execute.return_value.data = [
            dict(id="entry", user_id="owner", delivery_claim="token",
                 entry_mode="recurring", recurring_pending_year=2026)
        ]
        query.gt.return_value.execute.return_value.data = []
        with (
            patch.object(hb, "mark_entries_complete") as mark,
            patch.object(hb, "send_batch_emails") as send,
        ):
            hb.reconcile_accepted(db)
            mark.assert_called_once_with(db, "owner", ["entry"], "token", "recurring", 2026)
            send.assert_not_called()
        updates = db.table.return_value.update.return_value
        updates.eq.return_value.eq.return_value.lt.return_value.execute.return_value.data = []
        hb.requeue_stale_sending_entries(db, NOW)
        db.table.return_value.update.return_value.eq.return_value.eq.assert_called_with("delivery_accepted", False)

    def test_concurrent_provider_request_retries_but_key_conflict_stops(self):
        session = Mock()
        session.post.side_effect = [
            _DummyResponse(409, '{"name":"concurrent_idempotent_requests"}'),
            _DummyResponse(409, '{"name":"invalid_idempotent_request"}'),
        ]
        with patch.object(hb, "_get_http_session", return_value=session), patch.object(hb.time, "sleep"):
            result = hb._post_json_with_retries(
                "https://api.resend.com/emails/batch", headers={}, payload=[], idempotency_key="same"
            )
        self.assertEqual(result.status_code, 409)
        self.assertEqual(session.post.call_count, 2)

    def test_exhausted_quota_preserves_due_year_without_sending(self):
        db = Mock()
        p, e = fixture("quota", "recurring")
        with (
            patch.object(hb, "_resend_quota_exhausted", True),
            patch.object(hb, "claim_entry_for_sending") as claim,
            patch.object(hb, "send_batch_emails") as send,
        ):
            args = (db, p, [e], SECRET, "k", "from@x.co", "https://v.invalid", NOW, "recurring")
            self.assertEqual(hb._deliver(*args), 0)
            e["recurring_pending_year"] = 2027
            self.assertEqual(hb._deliver(*args), 0)
            db.table.return_value.update.assert_called_once_with({"recurring_pending_year": 2027})
            claim.assert_not_called()
            send.assert_not_called()

    def test_transport_outage_and_next_run_use_one_request_identity_per_delivery(self):
        for kind in ("vault", "scheduled", "recurring"):
            with self.subTest(kind=kind):
                p, e = fixture("retry", "recurring" if kind == "recurring" else "standard")
                if kind == "scheduled":
                    p["app_mode"] = kind
                    e["scheduled_at"] = NOW.isoformat()
                session = Mock()
                session.post.side_effect = [
                    hb.requests.Timeout(), _DummyResponse(503), hb.requests.Timeout(),
                    _DummyResponse(502), _DummyResponse(200, '{"data":[{"id":"accepted"}]}'),
                ]
                with (
                    patch.object(hb, "_get_http_session", return_value=session),
                    patch.object(hb, "_pace_resend"),
                    patch.object(hb.time, "sleep"),
                    patch.object(hb, "claim_entry_for_sending", return_value=True),
                    patch.object(hb, "release_entry_lock") as release,
                    patch.object(hb, "mark_entries_complete") as commit,
                ):
                    args = (Mock(), p, [e], SECRET, "k", "from@x.co", "https://v.invalid")
                    self.assertEqual(hb._deliver(*args, NOW, kind), 0)
                    self.assertEqual(session.post.call_count, 4)
                    commit.assert_not_called()
                    release.assert_called_once()
                    self.assertEqual(hb._deliver(*args, NOW.replace(minute=15), kind), 1)
                    commit.assert_called_once()
                requests = [call.kwargs for call in session.post.call_args_list]
                self.assertEqual(len(requests), 5)
                self.assertEqual(len({r["headers"]["Idempotency-Key"] for r in requests}), 1)
                self.assertTrue(all(r["json"] == requests[0]["json"] for r in requests))

    def test_5000_due_profiles(self):
        """Exercise the real paged scan, AES/HMAC, templating and worker pool with fake I/O."""
        n = 5000
        profiles, entries = map(
            dict,
            zip(
                *(
                    ((p["id"], p), (e["id"], e))
                    for p, e in (fixture(f"{i:05}") for i in range(n))
                )
            ),
        )
        committed, accepted = set(), set()
        guard = threading.Lock()
        calls = []

        class Query:
            def __init__(self, table):
                self.table = table
                self.filters = {}
                self.size = 1000
                self.cursor = ""

            def select(self, fields):
                self.fields = fields.split(",")
                return self

            def eq(self, field, value):
                self.filters[field] = {value}
                return self

            def in_(self, field, values):
                self.filters[field] = set(values)
                return self

            def limit(self, size):
                self.size = size
                return self

            def gt(self, field, value):
                self.cursor = value
                return self

            def order(self, field):
                return self

            def execute(self):
                calls.append(self.table)
                source = profiles if self.table == "profiles" else entries
                rows = []
                for k, row in source.items():
                    if k > self.cursor and all(
                        row.get(field) in values
                        for field, values in self.filters.items()
                    ):
                        rows.append({field: row.get(field) for field in self.fields})
                    if len(rows) >= min(
                        self.size, 41 if "payload_encrypted" in self.fields else 73
                    ):
                        break
                return SimpleNamespace(data=rows)

        # Detail fetches are also capped by this fake API, as on a project
        # with a custom Max Rows limit. Missing details must be re-paged.
        def complete(client, uid, ids, token, kind, year):
            with guard:
                if uid in committed or ids != ["e" + uid]:
                    raise AssertionError("Duplicate or mismatched delivery")
                committed.add(uid)

        def post(url, **kwargs):
            with guard:
                accepted.add(kwargs["idempotency_key"])
            return _DummyResponse(200, '{"data":[{"id":"accepted"}]}')

        db = Mock()
        db.table.side_effect = lambda name: (
            Query(name) if name in ("profiles", "vault_entries") else Mock()
        )
        env = {
            "SUPABASE_URL": "https://db.invalid",
            "SUPABASE_SERVICE_ROLE_KEY": "test",
            "SERVER_SECRET": SECRET,
            "RESEND_API_KEY": "mock",
            "RESEND_FROM_EMAIL": "from@example.invalid",
            "VIEWER_BASE_URL": "https://v.invalid",
        }
        with (
            patch.dict(os.environ, env, clear=True),
            patch.object(hb, "create_client", return_value=db),
            patch.object(hb, "requeue_stale_sending_entries"),
            patch.object(hb, "_drain_audio_cleanup"),
            patch.object(hb, "cleanup_sent_entries"),
            patch.object(hb, "cleanup_bot_accounts"),
            patch.object(hb, "claim_entry_for_sending", return_value=True),
            patch.object(hb, "mark_entries_complete", side_effect=complete),
            patch.object(hb, "_post_json_with_retries", side_effect=post),
            contextlib.redirect_stdout(io.StringIO()) as log,
        ):
            start = time.monotonic()
            result = hb.main()
        self.assertEqual(result, 0, log.getvalue()[:1000])
        self.assertEqual(len(committed), n)
        self.assertEqual(len(accepted), n)
        self.assertEqual(hb._metrics["entries_delivered"], n)
        self.assertLess(len(calls), 500)
        print(
            f"Simulated {n} due profiles in {time.monotonic() - start:.2f}s, {len(calls)} read requests"
        )
