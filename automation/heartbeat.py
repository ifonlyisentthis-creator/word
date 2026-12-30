import base64
import calendar
import threading
import uuid
from concurrent.futures import ThreadPoolExecutor
import hashlib
import hmac
import html as html_mod
import json
import os
import random
import re
import sys
from collections import deque
import time
from datetime import datetime, timedelta, timezone
from dataclasses import dataclass

import requests
from google.auth.transport.requests import Request as GoogleAuthRequest
from google.oauth2 import service_account
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from supabase import create_client


AUDIO_BUCKET = "vault-audio"

PAID_STATUSES = {"pro", "lifetime", "premium"}

WARNING_WINDOW = timedelta(days=1)

PUSH_66_REMAINING_FRACTION = 0.66

PUSH_33_REMAINING_FRACTION = 0.33

FCM_SCOPE = "https://www.googleapis.com/auth/firebase.messaging"

PAGE_SIZE = 1000

PROFILE_BATCH_SIZE = 100

PROFILE_SELECT_FIELDS = (
    "id,email,sender_name,status,subscription_status,last_check_in,timer_days,deletion_requested_at,"
    "hmac_key_encrypted,warning_sent_at,push_66_sent_at,push_33_sent_at,"
    "selected_theme,selected_soul_fire,created_at,downgrade_email_pending,app_mode,updated_at"
)

REQUEST_TIMEOUT_SECONDS = 30

HTTP_RETRY_DELAYS_SECONDS = (1, 3, 8)

STALE_SENDING_LOCK_MINUTES = 30

_EMAIL_RE = re.compile(r"^[^@\s<>,;]+@[^@\s<>,;]+\.[^@\s<>,;]+$")

MAX_RUNTIME_SECONDS = 5.5 * 3600  # 5h30m — exit gracefully before GH Actions 6h limit

RESEND_INTER_CHUNK_DELAY = 0.15  # seconds between batch chunks to respect rate limits

REVENUECAT_ENTITLEMENT_ID = os.getenv("REVENUECAT_ENTITLEMENT_ID") or "AfterWord Pro"

RC_VERIFY_RATE_LIMIT_DELAY = (
    1.1  # seconds between RC API calls — RC V1 limit is ~60 req/min
)

# Free-tier themes and soul fires (used in multiple downgrade checks)
FREE_THEMES = frozenset({"oledVoid", "midnightFrost", "shadowRose", None})
FREE_SOUL_FIRES = frozenset({"etherealOrb", "goldenPulse", "nebulaHeart", None})

_local = threading.local()
_metric_lock = threading.Lock()
_rate_lock = threading.Lock()
_next_resend = 0.0
_RESEND_INTERVAL = 1 / max(
    1, min(50, int(os.getenv("RESEND_REQUESTS_PER_SECOND") or "8"))
)

_resend_quota_exhausted = (
    False  # set True when Resend daily limit (100/day free) is hit
)


# ── Stdout capture (tee to buffer + real stdout) ──
class _TeeWriter:
    """Mirror a bounded tail of diagnostics for the admin dashboard."""

    def __init__(self, original):
        self._original = original
        self._buffer = deque(maxlen=1000)
        self._lock = threading.Lock()

    def write(self, s):
        with self._lock:
            self._original.write(s)
            self._buffer.append(s[:1000])

    def flush(self):
        self._original.flush()

    def getvalue(self):
        return "".join(self._buffer)[-100000:]


_log_buffer: _TeeWriter | None = None

# ── Heartbeat run metrics (populated during execution, stored in DB at end) ──
_metrics = {
    "emails_sent": 0,
    "emails_failed": 0,
    "pushes_sent": 0,
    "pushes_failed": 0,
    "entries_delivered": 0,
    "entries_destroyed": 0,
    "entries_cleaned_up": 0,
    "bots_cleaned_up": 0,
    "recurring_sent": 0,
    "scheduled_delivered": 0,
    "downgrades_processed": 0,
    "rc_verifications": 0,
    "errors": [],
    "warnings": [],
}


def _reset_metrics():
    for key in _metrics:
        _metrics[key] = [] if key in ("warnings", "errors") else 0


def _increment(key, count=1):
    with _metric_lock:
        _metrics[key] += count


def _record_error(msg: str):
    print(f"ERROR: {msg}")
    with _metric_lock:
        _metrics["errors"] = (_metrics["errors"] + [msg[:500]])[-50:]


def _record_warning(msg: str):
    with _metric_lock:
        _metrics["warnings"] = (_metrics["warnings"] + [msg[:500]])[-50:]


def _mark_resend_quota_exhausted(response: requests.Response) -> bool:
    global _resend_quota_exhausted
    if response.status_code != 429:
        return False
    try:
        code = response.json().get("name")
    except (ValueError, AttributeError):
        return False
    if code in ("daily_quota_exceeded", "monthly_quota_exceeded"):
        _resend_quota_exhausted = True
        _record_warning("Email quota exhausted. Pending deliveries retained.")
        return True
    return False


def _pace_resend():
    global _next_resend
    with _rate_lock:
        if _resend_quota_exhausted:
            raise RuntimeError("Resend quota exhausted")
        time.sleep(max(0, _next_resend - time.monotonic()))
        _next_resend = time.monotonic() + _RESEND_INTERVAL


def _get_http_session() -> requests.Session:
    if not hasattr(_local, "http"):
        _local.http = requests.Session()
    return _local.http


def iter_active_profiles(
    client, page_size: int = PROFILE_BATCH_SIZE, status: str = "active"
):
    """Yield active profiles via keyset pagination to avoid offset-skip issues.
    Heartbeat mutates profile.status while processing users. Offset pagination can
    skip rows when the filtered set shrinks mid-run. Keyset pagination on `id`
    remains stable under those updates.
    """
    last_seen_id: str | None = None
    while True:
        query = (
            client.table("profiles")
            .select(PROFILE_SELECT_FIELDS)
            .eq("status", status)
            .order("id")
            .limit(page_size)
        )
        if last_seen_id is not None:
            query = query.gt("id", last_seen_id)
        response = query.execute()
        batch = response.data or []
        if not batch:
            break
        yield batch
        last_seen_id = str(batch[-1]["id"])


def get_env(name: str, default: str | None = None) -> str:
    value = os.getenv(name, default)
    if value is None or value == "":
        raise RuntimeError(f"Missing required environment variable: {name}")
    return value


def parse_iso(value: str | None) -> datetime | None:
    if not value:
        return None
    if value.endswith("Z"):
        value = value.replace("Z", "+00:00")
    parsed = datetime.fromisoformat(value)
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


@dataclass(frozen=True)
class TimerState:
    last_check_in: datetime
    deadline: datetime
    total_seconds: int
    remaining_seconds: int
    remaining_fraction: float
    push_66_at: datetime
    push_33_at: datetime
    email_24h_at: datetime


def _normalize_timer_days(timer_days: int | str | None) -> int:
    if timer_days is None:
        return 30  # match Flutter default — users who never checked in get 30 days
    try:
        parsed = int(timer_days)
    except (ValueError, TypeError):  # noqa: BLE001
        return 30
    return max(1, parsed)


def _compute_trigger_from_remaining(
    *,
    last_check_in: datetime,
    total_seconds: int,
    remaining_fraction: float,
) -> datetime:
    elapsed_fraction = 1.0 - remaining_fraction
    elapsed_seconds = max(0.0, min(1.0, elapsed_fraction)) * total_seconds
    return last_check_in + timedelta(seconds=elapsed_seconds)


def build_timer_state(
    last_check_in: datetime, timer_days: int | str | None, now: datetime
) -> TimerState:
    normalized_days = _normalize_timer_days(timer_days)
    total_seconds = normalized_days * 86400
    deadline = last_check_in + timedelta(seconds=total_seconds)
    remaining_seconds = max(int((deadline - now).total_seconds()), 0)
    remaining_fraction = remaining_seconds / total_seconds if total_seconds > 0 else 0.0
    push_66_at = _compute_trigger_from_remaining(
        last_check_in=last_check_in,
        total_seconds=total_seconds,
        remaining_fraction=PUSH_66_REMAINING_FRACTION,
    )
    push_33_at = _compute_trigger_from_remaining(
        last_check_in=last_check_in,
        total_seconds=total_seconds,
        remaining_fraction=PUSH_33_REMAINING_FRACTION,
    )
    email_24h_at = deadline - WARNING_WINDOW
    if email_24h_at < last_check_in:
        email_24h_at = last_check_in
    return TimerState(
        last_check_in=last_check_in,
        deadline=deadline,
        total_seconds=total_seconds,
        remaining_seconds=remaining_seconds,
        remaining_fraction=remaining_fraction,
        push_66_at=push_66_at,
        push_33_at=push_33_at,
        email_24h_at=email_24h_at,
    )


def _already_marked_in_cycle(sent_at: datetime | None, last_check_in: datetime) -> bool:
    return bool(sent_at and sent_at >= last_check_in)


def should_send_push_66(profile: dict, timer_state: TimerState, now: datetime) -> bool:
    if now < timer_state.push_66_at:
        return False
    push_66_sent = parse_iso(profile.get("push_66_sent_at"))
    return not _already_marked_in_cycle(push_66_sent, timer_state.last_check_in)


def should_send_push_33(profile: dict, timer_state: TimerState, now: datetime) -> bool:
    if now < timer_state.push_33_at:
        return False
    push_33_sent = parse_iso(profile.get("push_33_sent_at"))
    return not _already_marked_in_cycle(push_33_sent, timer_state.last_check_in)


def should_send_24h_warning_email(
    profile: dict, timer_state: TimerState, now: datetime
) -> bool:
    if now < timer_state.email_24h_at:
        return False
    if not is_paid(profile.get("subscription_status")):
        return False
    warning_sent_at = parse_iso(profile.get("warning_sent_at"))
    return not _already_marked_in_cycle(warning_sent_at, timer_state.last_check_in)


def decode_secret_box(encoded: str) -> tuple[bytes, bytes, bytes]:
    parts = encoded.split(".")
    if len(parts) != 3:
        raise ValueError("Invalid encrypted payload format.")
    nonce = base64.b64decode(parts[0], validate=True)
    cipher_text = base64.b64decode(parts[1], validate=True)
    mac = base64.b64decode(parts[2], validate=True)
    if len(nonce) != 12 or len(mac) != 16:
        raise ValueError("Invalid encrypted payload dimensions")
    return nonce, cipher_text, mac


def decrypt_with_server_secret(
    encoded: str, server_secret: str, user_id: str | None = None
) -> bytes:
    aad = None
    if encoded.startswith("v2:"):
        if not user_id:
            raise ValueError("Account context is required")
        encoded = encoded[3:]
        aad = f"afterword:v2:{user_id}".encode()
    nonce, cipher_text, mac = decode_secret_box(encoded)
    key = hashlib.sha256(server_secret.encode("utf-8")).digest()
    aes = AESGCM(key)
    combined = cipher_text + mac
    return aes.decrypt(nonce, combined, aad)


def extract_server_ciphertext(value: str) -> str:
    if not value:
        return value
    try:
        decoded = json.loads(value)
    except Exception:  # noqa: BLE001
        return value

    if isinstance(decoded, dict):
        server = decoded.get("server")
        if isinstance(server, str) and server:
            return server
    return value


def compute_hmac_signature(message: str, key_bytes: bytes) -> str:
    digest = hmac.new(key_bytes, message.encode("utf-8"), hashlib.sha256).digest()
    return base64.b64encode(digest).decode("utf-8")


def is_paid(subscription_status: str | None) -> bool:
    if not subscription_status:
        return False
    return subscription_status.lower() in PAID_STATUSES


def build_viewer_link(base_url: str, entry_id: str) -> str:
    return f"{base_url.rstrip('/')}/?entry={entry_id}"


def _is_retryable_http_status(status_code: int) -> bool:
    return status_code in (408, 425, 429, 500, 502, 503, 504)


def _post_json_with_retries(
    url: str,
    *,
    headers: dict[str, str],
    payload: dict | list[dict],
    idempotency_key: str | None = None,
    timeout: int = REQUEST_TIMEOUT_SECONDS,
) -> requests.Response:
    request_headers = dict(headers)
    if idempotency_key:
        request_headers["Idempotency-Key"] = idempotency_key
    for attempt in range(len(HTTP_RETRY_DELAYS_SECONDS) + 1):
        try:
            if url.startswith("https://api.resend.com/"):
                _pace_resend()
            response = _get_http_session().post(
                url,
                headers=request_headers,
                json=payload,
                allow_redirects=False,
                timeout=timeout,
            )
        except requests.RequestException as exc:
            if attempt < len(HTTP_RETRY_DELAYS_SECONDS):
                base_delay = HTTP_RETRY_DELAYS_SECONDS[attempt]
                delay = base_delay + random.uniform(0, base_delay * 0.25)
                print(
                    f"HTTP request failed ({type(exc).__name__}); retrying in {delay}s "
                    f"[{attempt + 1}/{len(HTTP_RETRY_DELAYS_SECONDS) + 1}]"
                )
                time.sleep(delay)
                continue
            raise
        if url.startswith("https://api.resend.com/") and _mark_resend_quota_exhausted(
            response
        ):
            return response
        retryable = _is_retryable_http_status(response.status_code)
        if response.status_code == 409 and idempotency_key:
            try:
                retryable = response.json().get("name") == "concurrent_idempotent_requests"
            except (ValueError, AttributeError):
                pass
        if retryable and attempt < len(HTTP_RETRY_DELAYS_SECONDS):
            base_delay = HTTP_RETRY_DELAYS_SECONDS[attempt]
            delay = base_delay + random.uniform(0, base_delay * 0.25)
            retry_after = getattr(response, "headers", {}).get("Retry-After", "")
            if retry_after.isdigit():
                if int(retry_after) > 60:
                    return response
                delay = max(delay, int(retry_after))
            print(
                f"HTTP {response.status_code} retry in {delay}s "
                f"[{attempt + 1}/{len(HTTP_RETRY_DELAYS_SECONDS) + 1}]"
            )
            time.sleep(delay)
            continue
        return response
    raise RuntimeError("Unreachable retry state")


def _format_from_address(from_email: str) -> str:
    """Ensure from address has a display name for deliverability."""
    if "<" in from_email:
        return from_email  # Already formatted as 'Name <email>'
    return f"Afterword <{from_email}>"


def _extract_email_address(address: str) -> str:
    """Extract raw email address from either 'Name <email>' or 'email'."""
    raw = (address or "").strip()
    if "<" in raw and ">" in raw:
        start = raw.find("<") + 1
        end = raw.find(">", start)
        if end > start:
            return raw[start:end].strip()
    return raw


def wrap_email_html(
    body_html: str,
    *,
    unsubscribe_email: str,
    preheader: str = "",
) -> str:
    """Wrap email body HTML in a premium card layout with dark header.
    Args:
        preheader: Hidden text that appears in inbox preview but not in the
            rendered email. Feeding Gmail's AI a conversational snippet
            dramatically reduces Promotions/Spam classification.
    """
    preheader_block = ""
    if preheader:
        safe_preheader = html_mod.escape(preheader)
        preheader_block = (
            f'<div style="display:none;font-size:1px;color:#f0f0f0;'
            f"line-height:1px;max-height:0px;max-width:0px;opacity:0;"
            f'overflow:hidden">{safe_preheader}'
            "&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;"
            "&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;"
            "&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;"
            "</div>"
        )
    conversational_footer = (
        '<p style="margin:24px 0 0;color:#9a9a9a;font-size:12px;line-height:1.6">'
        "Afterword is a time-locked digital vault app that securely stores "
        "your encrypted messages and delivers them to people you choose. "
        "You are receiving this email because you have an Afterword account. "
        "If you have any questions, simply reply to this email and a real "
        "person will get back to you.</p>"
    )
    return (
        "<!DOCTYPE html>"
        '<html lang="en">'
        '<head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1.0">'
        "</head>"
        '<body style="margin:0;padding:0;background-color:#f0f0f0;'
        "font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,"
        'Helvetica,Arial,sans-serif">'
        f"{preheader_block}"
        '<div style="max-width:560px;margin:32px auto;background:#ffffff;'
        'border-radius:12px;overflow:hidden">'
        '<div style="background:#0a0a0a;padding:24px 32px">'
        '<span style="color:#ffffff;font-size:22px;font-weight:700;'
        'letter-spacing:0.3px">Afterword</span>'
        "</div>"
        '<div style="padding:28px 32px;font-size:15px;line-height:1.7;'
        'color:#1a1a1a">'
        f"{body_html}"
        f"{conversational_footer}"
        "</div>"
        '<div style="padding:16px 32px 20px;border-top:1px solid #eee;'
        'font-size:11px;color:#999999;line-height:1.5">'
        "Afterword &middot; afterword-app.com<br>"
        f'<a href="mailto:{unsubscribe_email}?subject=Unsubscribe" '
        'style="color:#999999;text-decoration:underline">Unsubscribe</a>'
        "</div>"
        "</div>"
        "</body></html>"
    )


def send_email(
    api_key: str,
    from_email: str,
    to_email: str,
    subject: str,
    text: str,
    html: str,
    *,
    idempotency_key: str | None = None,
    preheader: str = "",
) -> None:
    if _resend_quota_exhausted:
        raise RuntimeError("Resend daily quota exhausted — email deferred to next run")
    formatted_from = _format_from_address(from_email)
    reply_to_email = _extract_email_address(from_email)
    wrapped_html = wrap_email_html(
        html,
        unsubscribe_email=reply_to_email,
        preheader=preheader,
    )
    payload: dict = {
        "from": formatted_from,
        "to": [to_email],
        "subject": subject,
        "text": text,
        "html": wrapped_html,
        "reply_to": reply_to_email,
        "headers": {
            "List-Unsubscribe": f"<mailto:{reply_to_email}?subject=Unsubscribe>",
            "List-Unsubscribe-Post": "List-Unsubscribe=One-Click",
        },
    }
    response = _post_json_with_retries(
        "https://api.resend.com/emails",
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
        },
        payload=payload,
        idempotency_key=idempotency_key,
    )
    if not 200 <= response.status_code < 300:
        _increment("emails_failed", 1)
        _mark_resend_quota_exhausted(response)
        raise RuntimeError(f"Resend error: {response.status_code}")
    if not response.json().get("id"):
        raise RuntimeError("Missing Resend acknowledgement")
    _increment("emails_sent", 1)


def send_warning_email(
    profile: dict,
    deadline: datetime,
    resend_key: str,
    from_email: str,
    *,
    remaining_fraction: float = 0.0,
) -> None:
    email = profile.get("email")
    if not email:
        return
    sender_name = profile.get("sender_name") or "Afterword"
    deadline_text = deadline.strftime("%b %d, %Y at %I:%M %p UTC")
    # Contextual urgency based on remaining fraction
    if remaining_fraction <= 0.10:
        urgency_line = "Your vault is about to execute."
        subject = f"URGENT: Afterword timer expires {deadline.strftime('%b %d')}"
    elif remaining_fraction <= 0.33:
        urgency_line = "Your timer is running critically low."
        subject = f"Afterword warning: timer expires {deadline.strftime('%b %d')}"
    elif remaining_fraction <= 0.66:
        urgency_line = "Your timer is past the halfway mark."
        subject = f"Afterword reminder: check in before {deadline.strftime('%b %d')}"
    else:
        urgency_line = "This is an automated check-in reminder."
        subject = "Afterword reminder: check in now"
    text = (
        f"Hi {sender_name},\n\n"
        f"{urgency_line}\n\n"
        f"Your Afterword timer expires on {deadline_text}.\n"
        "Open the app to check in and keep your vault secure.\n\n"
        "If you are safe, open Afterword today to reset your timer.\n\n"
        "— The Afterword Team\n\n"
        "Afterword is a time-locked digital vault app. You are receiving this email "
        "because you have an active Afterword account with vault entries.\n\n"
        "To unsubscribe, reply to this email with subject 'Unsubscribe'."
    )
    safe_name = html_mod.escape(sender_name)
    html = (
        f'<p style="margin:0 0 16px">Hi {safe_name},</p>'
        f'<p style="margin:0 0 16px">{urgency_line}</p>'
        f'<p style="margin:0 0 16px">Your Afterword timer expires on '
        f"<strong>{deadline_text}</strong>. "
        "Open the app to check in and keep your vault secure.</p>"
        '<p style="margin:0 0 24px">If you are safe, open Afterword today to reset your timer.</p>'
        '<p style="margin:0;color:#666666;font-size:13px">&mdash; The Afterword Team</p>'
    )
    idempotency_key = (
        f"warning-{profile.get('id', 'unknown')}-{deadline.date().isoformat()}"
    )
    send_email(
        resend_key,
        from_email,
        email,
        subject,
        text,
        html,
        idempotency_key=idempotency_key,
        preheader=f"Hi {sender_name}, your Afterword timer needs attention — check in to keep your vault secure.",
    )


def get_fcm_access_token(service_account_info: dict) -> str:
    credentials = service_account.Credentials.from_service_account_info(
        service_account_info,
        scopes=[FCM_SCOPE],
    )
    request = GoogleAuthRequest()
    credentials.refresh(request)
    if not credentials.token:
        raise RuntimeError("Unable to mint FCM access token")
    return credentials.token


def send_push_v1(
    project_id: str,
    access_token: str,
    fcm_token: str,
    title: str,
    body: str,
    data: dict[str, str] | None = None,
) -> requests.Response:
    url = f"https://fcm.googleapis.com/v1/projects/{project_id}/messages:send"
    notification: dict = {"title": title, "body": body}
    payload: dict = {
        "message": {
            "token": fcm_token,
            "notification": notification,
        }
    }
    if data:
        payload["message"]["data"] = data
    # Android notification tag prevents device-side collapsing between
    # different push types (66%, 33%, warning, executed).
    tag = (data or {}).get("type") or "afterword"
    payload["message"]["android"] = {
        "notification": {"tag": tag},
    }

    response = _post_json_with_retries(
        url,
        headers={
            "Authorization": f"Bearer {access_token}",
            "Content-Type": "application/json",
        },
        payload=payload,
    )
    if 200 <= response.status_code < 300:
        _increment("pushes_sent", 1)
    else:
        _increment("pushes_failed", 1)
    return response


def build_fcm_context(firebase_sa_json: str) -> dict | None:
    """Parse Firebase SA JSON and mint an access token once per heartbeat run."""
    if not firebase_sa_json:
        return None
    try:
        sa_info = json.loads(firebase_sa_json)
    except Exception as exc:  # noqa: BLE001
        print(f"Invalid FIREBASE_SERVICE_ACCOUNT_JSON: {type(exc).__name__}")
        return None
    project_id = sa_info.get("project_id")
    if not project_id:
        print("FIREBASE_SERVICE_ACCOUNT_JSON missing project_id")
        return None
    try:
        access_token = get_fcm_access_token(sa_info)
    except Exception as exc:  # noqa: BLE001
        print(f"Failed to mint FCM access token: {type(exc).__name__}")
        return None
    return {
        "project_id": project_id,
        "access_token": access_token,
        "service_account_info": sa_info,
    }


def refresh_fcm_access_token(fcm_ctx: dict) -> bool:
    sa_info = fcm_ctx.get("service_account_info")
    if not isinstance(sa_info, dict):
        return False
    try:
        fcm_ctx["access_token"] = get_fcm_access_token(sa_info)
        return True
    except Exception as exc:  # noqa: BLE001
        print(f"Failed to refresh FCM access token: {type(exc).__name__}")
        return False


def _is_invalid_fcm_token_response(response_text: str) -> bool:
    lowered = response_text.lower()
    return (
        "unregistered" in lowered
        or "registration-token-not-registered" in lowered
        or "invalid registration token" in lowered
        or "requested entity was not found" in lowered
    )


def _send_push_to_user(
    client,
    user_id: str,
    fcm_ctx: dict,
    title: str,
    body: str,
    data: dict[str, str] | None = None,
) -> bool:
    """Send a push notification to all devices for a user.
    Returns True if at least one push was successfully delivered.
    """
    tokens_response = (
        client.table("push_devices")
        .select("fcm_token")
        .eq("user_id", user_id)
        .execute()
    )
    rows = tokens_response.data or []
    tokens = list(
        dict.fromkeys(
            str(row.get("fcm_token")).strip() for row in rows if row.get("fcm_token")
        )
    )
    if not tokens:
        print(f"No FCM tokens for user {user_id}, push skipped")
        return False
    sent = False
    for token in tokens:
        try:
            response = send_push_v1(
                project_id=fcm_ctx["project_id"],
                access_token=fcm_ctx["access_token"],
                fcm_token=token,
                title=title,
                body=body,
                data=data,
            )
        except requests.RequestException as exc:
            print(f"Push request failed for user {user_id}: {type(exc).__name__}")
            continue
        if response.status_code in (401, 403) and refresh_fcm_access_token(fcm_ctx):
            try:
                response = send_push_v1(
                    project_id=fcm_ctx["project_id"],
                    access_token=fcm_ctx["access_token"],
                    fcm_token=token,
                    title=title,
                    body=body,
                    data=data,
                )
            except requests.RequestException as exc:
                print(f"Push retry failed for user {user_id}: {type(exc).__name__}")
                continue
        if not 200 <= response.status_code < 300:
            text = response.text or ""
            if _is_invalid_fcm_token_response(text):
                client.table("push_devices").delete().eq("user_id", user_id).eq(
                    "fcm_token", token
                ).execute()
                continue
            print(f"Push failed for user {user_id}: {response.status_code}")
            continue
        sent = True
    return sent


def send_warning_push(
    client,
    user_id: str,
    sender_name: str,
    deadline: datetime,
    fcm_ctx: dict | None,
    *,
    now_utc: datetime | None = None,
    remaining_fraction: float = 1.0,
    push_stage: str = "warning",
) -> bool:
    """Returns True if push was actually delivered to at least one device."""
    if fcm_ctx is None:
        return False
    # Compute human-friendly remaining time (timezone-safe because it's relative)
    now = now_utc or datetime.now(timezone.utc)
    remaining = deadline - now
    total_hours = max(0, remaining.total_seconds() / 3600)
    total_days = remaining.days
    if total_hours < 1:
        time_left = "less than 1 hour"
    elif total_hours < 24:
        h = int(total_hours)
        time_left = f"~{h} hour{'s' if h != 1 else ''}"
    elif total_days < 2:
        time_left = "~1 day"
    else:
        time_left = f"~{total_days} days"
    # Format deadline in a human-friendly way
    deadline_str = deadline.strftime("%b %d, %Y at %I:%M %p UTC")
    if remaining_fraction <= 0.10:
        urgency = f"Only {time_left} left — your vault executes {deadline_str}."
    elif remaining_fraction <= 0.33:
        urgency = f"{time_left} remaining. Timer expires {deadline_str}."
    else:
        urgency = f"{time_left} remaining. Deadline: {deadline_str}."
    return _send_push_to_user(
        client,
        user_id,
        fcm_ctx,
        title="Afterword — check in now",
        body=f"Hi {sender_name}, {urgency} Open the app to check in.",
        data={"type": push_stage},
    )


def send_executed_push(
    client,
    user_id: str,
    entry_id: str,
    entry_title: str,
    fcm_ctx: dict | None,
    *,
    action: str = "send",
) -> bool:
    """Returns True if push was actually delivered to at least one device."""
    if fcm_ctx is None:
        return False
    safe_title = entry_title or "Untitled"
    verb = "destroyed" if action == "destroy" else "sent"
    return _send_push_to_user(
        client,
        user_id,
        fcm_ctx,
        title="Afterword executed",
        body=f"Your entry '{safe_title}' was {verb}.",
        data={"type": "executed", "entry_id": entry_id},
    )


def _fragment_security_key(key: str) -> tuple[str, str]:
    """Break a Base64 key into 3 chunks separated by spaces.
    Disguises the continuous high-entropy string as a standard reference
    code, lowering heuristic risk scores in email spam filters that flag
    contiguous Base64 strings as obfuscated payloads.
    Returns (plain_text, html_text) with double-space and &nbsp; separators.
    """
    n = len(key)
    third = n // 3
    r = n % 3
    c1 = third + (1 if r > 0 else 0)
    c2 = c1 + third + (1 if r > 1 else 0)
    parts = [key[:c1], key[c1:c2], key[c2:]]
    return (
        "  ".join(parts),
        "&nbsp;&nbsp;".join(html_mod.escape(p) for p in parts),
    )


def build_unlock_email_payload(
    recipient_email: str,
    entry_id: str,
    sender_name: str,
    entry_title: str,
    viewer_link: str,
    security_key: str,
    from_email: str,
) -> dict:
    """Build the Resend email payload for a beneficiary unlock email.
    Structured to land in the Primary inbox:
    - Simple <div dir="ltr"> HTML mimicking a native Gmail client message
    - No styled buttons, dark headers, or marketing layout
    - Key fragmented into 3 chunks to avoid Base64 pattern detection
    - No List-Unsubscribe header (this is a 1-to-1 delivery, not bulk)
    - Plain text and HTML in exact parity
    - Title excluded from body to avoid triggering content filters
    """
    formatted_from = _format_from_address(from_email)
    sender_name = " ".join(sender_name.split())[:120]
    safe_sender = html_mod.escape(sender_name)
    safe_link = html_mod.escape(viewer_link)
    key_plain, key_html = _fragment_security_key(security_key)
    subject = f"A personal message from {sender_name}"
    text = (
        "Hi,\n\n"
        f"{sender_name} asked me to ensure you received this message.\n\n"
        "They prepared a private digital vault for you via our service, "
        "which they scheduled for delivery at this specific time. Per their "
        "instructions, the file has been secured, and no one else has "
        "access to it.\n\n"
        "You can view their message here:\n"
        f"{viewer_link}\n\n"
        "To unlock it, you will need the unique access sequence "
        "they generated for you:\n\n"
        f"  {key_plain}\n\n"
        "Please keep this sequence safe. For your privacy, this is an "
        "automated delivery and this inbox is not monitored for replies.\n\n"
        "If you don't recognise the sender, feel free to ignore this.\n\n"
        "Take care,\n\n"
        "The Afterword Team\n"
        "https://afterword-app.com"
    )
    html = (
        '<div dir="ltr">'
        '<div style="font-family:Arial,Helvetica,sans-serif;font-size:14px;'
        'color:#222222;line-height:1.5">'
        "<p>Hi,</p>"
        f"<p>{safe_sender} asked me to ensure you received this message.</p>"
        "<p>They prepared a private digital vault for you via our service, "
        "which they scheduled for delivery at this specific time. Per their "
        "instructions, the file has been secured, and no one else has "
        "access to it.</p>"
        f"<p>You can view their message here:<br>"
        f'<a href="{safe_link}" style="color:#1155cc;text-decoration:underline">'
        f"{safe_link}</a></p>"
        "<p>To unlock it, you will need the unique access sequence "
        "they generated for you:</p>"
        "<p style=\"font-family:'Courier New',Courier,monospace;"
        "background-color:#f8f9fa;padding:12px;border-radius:4px;"
        "display:inline-block;letter-spacing:1px;"
        f'margin-top:5px;margin-bottom:5px">'
        f"{key_html}</p>"
        "<p>Please keep this sequence safe. For your privacy, this is an "
        "automated delivery and this inbox is not monitored for replies.</p>"
        "<p>If you don't recognise the sender, feel free to ignore this.</p>"
        "<p>Take care,</p>"
        "<p>The Afterword Team<br>"
        '<a href="https://afterword-app.com" style="color:#1155cc;'
        'text-decoration:none">https://afterword-app.com</a></p>'
        "</div></div>"
    )
    return {
        "from": formatted_from,
        "to": [recipient_email],
        "subject": subject,
        "text": text,
        "html": html,
        "headers": {},
    }


def build_zk_unlock_email_payload(
    recipient_email: str,
    entry_id: str,
    sender_name: str,
    entry_title: str,
    viewer_link: str,
    from_email: str,
) -> dict:
    """Build email payload for a zero-knowledge vault entry.
    Same deliverability-optimized format as build_unlock_email_payload but
    WITHOUT the security key. The sender chose self-managed key mode, so the
    beneficiary must obtain the key directly from the sender.
    """
    formatted_from = _format_from_address(from_email)
    sender_name = " ".join(sender_name.split())[:120]
    safe_sender = html_mod.escape(sender_name)
    safe_link = html_mod.escape(viewer_link)
    subject = f"A personal message from {sender_name}"
    text = (
        "Hi,\n\n"
        f"{sender_name} asked me to ensure you received this message.\n\n"
        "They prepared a private digital vault for you via our service, "
        "which they scheduled for delivery at this specific time. Per their "
        "instructions, the file has been secured with a self-managed access "
        "sequence that only they control.\n\n"
        "You can view their message here:\n"
        f"{viewer_link}\n\n"
        "To unlock it, you will need the unique access sequence "
        "they generated. Please contact them or check any instructions "
        "they may have left for you.\n\n"
        "For your privacy, this is an automated delivery and this inbox "
        "is not monitored for replies.\n\n"
        "If you don't recognise the sender, feel free to ignore this.\n\n"
        "Take care,\n\n"
        "The Afterword Team\n"
        "https://afterword-app.com"
    )
    html = (
        '<div dir="ltr">'
        '<div style="font-family:Arial,Helvetica,sans-serif;font-size:14px;'
        'color:#222222;line-height:1.5">'
        "<p>Hi,</p>"
        f"<p>{safe_sender} asked me to ensure you received this message.</p>"
        "<p>They prepared a private digital vault for you via our service, "
        "which they scheduled for delivery at this specific time. Per their "
        "instructions, the file has been secured with a self-managed access "
        "sequence that only they control.</p>"
        f"<p>You can view their message here:<br>"
        f'<a href="{safe_link}" style="color:#1155cc;text-decoration:underline">'
        f"{safe_link}</a></p>"
        "<p>To unlock it, you will need the unique access sequence "
        "they generated. Please contact them or check any instructions "
        "they may have left for you.</p>"
        "<p>For your privacy, this is an automated delivery and this inbox "
        "is not monitored for replies.</p>"
        "<p>If you don't recognise the sender, feel free to ignore this.</p>"
        "<p>Take care,</p>"
        "<p>The Afterword Team<br>"
        '<a href="https://afterword-app.com" style="color:#1155cc;'
        'text-decoration:none">https://afterword-app.com</a></p>'
        "</div></div>"
    )
    return {
        "from": formatted_from,
        "to": [recipient_email],
        "subject": subject,
        "text": text,
        "html": html,
        "headers": {},
    }


def send_unlock_email(
    recipient_email: str,
    entry_id: str,
    sender_name: str,
    entry_title: str,
    viewer_link: str,
    security_key: str,
    resend_key: str,
    from_email: str,
) -> None:
    """Send a single unlock email.  Kept for backward compatibility / simple cases."""
    if _resend_quota_exhausted:
        raise RuntimeError("Resend daily quota exhausted — email deferred to next run")
    payload = build_unlock_email_payload(
        recipient_email,
        entry_id,
        sender_name,
        entry_title,
        viewer_link,
        security_key,
        from_email,
    )
    response = _post_json_with_retries(
        "https://api.resend.com/emails",
        headers={
            "Authorization": f"Bearer {resend_key}",
            "Content-Type": "application/json",
        },
        payload=payload,
        idempotency_key=f"unlock-{entry_id}",
    )
    if not 200 <= response.status_code < 300:
        _mark_resend_quota_exhausted(response)
        raise RuntimeError(f"Resend error: {response.status_code}")
    if not response.json().get("id"):
        raise RuntimeError("Missing Resend acknowledgement")


RESEND_BATCH_LIMIT = 100


def send_batch_emails(
    api_key: str,
    payloads: list[dict],
    *,
    idempotency_key: str | None = None,
) -> list[dict]:
    """Send emails via the Resend batch endpoint, chunking if >100.
    Resend limits batch requests to 100 emails each.  This function
    automatically splits larger lists into sequential chunk requests,
    appending a chunk index to the idempotency key for uniqueness.
    Returns a flat list of ``{"id": "..."}`` dicts on success.
    Raises RuntimeError on the first chunk that fails (already-sent
    chunks are NOT rolled back — those emails are delivered).
    """
    if not payloads:
        return []
    if _resend_quota_exhausted:
        raise RuntimeError("Resend daily quota exhausted — batch deferred to next run")
    all_results: list[dict] = []
    for chunk_idx in range(0, len(payloads), RESEND_BATCH_LIMIT):
        chunk = payloads[chunk_idx : chunk_idx + RESEND_BATCH_LIMIT]
        chunk_key = None
        if idempotency_key:
            chunk_key = (
                idempotency_key
                if len(payloads) <= RESEND_BATCH_LIMIT
                else f"{idempotency_key}-{chunk_idx // RESEND_BATCH_LIMIT}"
            )
        response = _post_json_with_retries(
            "https://api.resend.com/emails/batch",
            headers={
                "Authorization": f"Bearer {api_key}",
                "Content-Type": "application/json",
            },
            payload=chunk,
            idempotency_key=chunk_key,
        )
        if not 200 <= response.status_code < 300:
            _mark_resend_quota_exhausted(response)
            raise RuntimeError(
                f"Resend batch error (chunk {chunk_idx // RESEND_BATCH_LIMIT}): "
                f"{response.status_code}"
            )
        data = response.json()
        chunk_results = data.get("data", data) if isinstance(data, dict) else data
        if (
            not isinstance(chunk_results, list)
            or len(chunk_results) != len(chunk)
            or any(
                not isinstance(r, dict)
                or not isinstance(r.get("id"), str)
                or not r["id"].strip()
                for r in chunk_results
            )
            or len({r["id"] for r in chunk_results}) != len(chunk)
        ):
            raise RuntimeError("Invalid Resend batch acknowledgement")
        all_results.extend(chunk_results)
        # Throttle between chunks to respect Resend rate limits
        if chunk_idx + RESEND_BATCH_LIMIT < len(payloads):
            time.sleep(RESEND_INTER_CHUNK_DELAY)
    return all_results


def _try_send_tampering_notification(
    client,
    profile: dict,
    resend_key: str,
    from_email: str,
    decryption_failures: int,
    now: datetime,
) -> None:
    """Best-effort email to user when AES-GCM decryption fails on their entries.
    This indicates genuine data corruption or tampering — NOT a simple HMAC key
    rotation.  AES-GCM is authenticated encryption; if the ciphertext or tag was
    modified, decryption raises an error.  This is the only scenario where we
    alert the user.
    """
    uid = profile.get("id", "?")
    email = profile.get("email")
    sender_name = profile.get("sender_name") or "Afterword"
    if not email:
        return
    subject = "Afterword — Important Security Notice"
    text = (
        f"Hi {sender_name},\n\n"
        f"Our system detected that {decryption_failures} vault "
        f"{'entry has' if decryption_failures == 1 else 'entries have'} "
        f"data that could not be verified.\n\n"
        f"This may indicate data corruption.  The affected "
        f"{'entry was' if decryption_failures == 1 else 'entries were'} "
        f"preserved and will not be sent until the issue is resolved.\n\n"
        f"If you recently restored your account on a new device, "
        f"please open the app and re-save any affected entries. "
        f"If you did not make changes, please contact support.\n\n"
        f"— The Afterword Team"
    )
    html = (
        f"<p>Hi {html_mod.escape(sender_name)},</p>"
        f"<p>Our system detected that <strong>{decryption_failures}</strong> vault "
        f"{'entry has' if decryption_failures == 1 else 'entries have'} "
        f"data that could not be verified.</p>"
        f"<p>This may indicate data corruption. The affected "
        f"{'entry was' if decryption_failures == 1 else 'entries were'} "
        f"preserved and will not be sent until the issue is resolved.</p>"
        f"<p>If you recently restored your account on a new device, "
        f"please open the app and re-save any affected entries. "
        f"If you did not make changes, please contact support.</p>"
        f"<p>— The Afterword Team</p>"
    )
    try:
        send_email(
            resend_key,
            from_email,
            email,
            subject,
            text,
            html,
            idempotency_key=f"tamper-{uid}-{now.date().isoformat()}",
            preheader="Important security notice about your Afterword vault.",
        )
        print(f"User {uid}: sent tampering notification email")
    except Exception as exc:  # noqa: BLE001
        print(
            f"User {uid}: failed to send tampering notification: {type(exc).__name__}"
        )


def claim_entry_for_sending(client, profile, entry, token, kind, year) -> bool:
    return (
        client.rpc(
            "heartbeat_claim",
            {
                "p_user": profile["id"],
                "p_entry": entry["id"],
                "p_version": entry["updated_at"],
                "p_claim": token,
                "p_kind": kind,
                "p_year": year,
            },
        )
        .execute()
        .data
        is True
    )


def release_entry_lock(client, entry_id: str, token: str) -> None:
    try:
        (
            client.table("vault_entries")
            .update({"status": "active", "delivery_claim": None})
            .eq("id", entry_id)
            .eq("status", "sending")
            .eq("delivery_claim", token)
            .execute()
        )
    except Exception:
        _record_error(f"Could not release claim for {entry_id}")


def mark_entries_complete(client, user_id, ids, token, kind, year) -> None:
    params = {
        "p_user": user_id,
        "p_ids": ids,
        "p_claim": token,
        "p_kind": kind,
        "p_year": year,
    }
    for attempt in range(3):
        try:
            if client.rpc("heartbeat_complete", params).execute().data is True:
                return
        except Exception:
            # The transaction may have committed before a transport timeout.
            try:
                rows = (
                    client.table("vault_entries")
                    .select("id,status,last_sent_year")
                    .eq("user_id", user_id)
                    .in_("id", ids)
                    .execute()
                    .data
                    or []
                )
                if kind == "destroy" and not rows:
                    return
                if (
                    kind != "destroy"
                    and len(rows) == len(ids)
                    and all(
                        r["status"] == "sent"
                        if kind != "recurring"
                        else r["last_sent_year"] == year
                        for r in rows
                    )
                ):
                    return
            except Exception:
                # A read can time out too. Continue retrying the fenced commit.
                pass
        if attempt < 2:
            time.sleep(1)
    raise RuntimeError("Delivery acknowledgement could not be committed")


def reconcile_accepted(client):
    """Recover provider acknowledgements without submitting the email again."""
    cursor = None
    while True:
        query = (
            client.table("vault_entries")
            .select("id,user_id,delivery_claim,entry_mode,scheduled_at,recurring_pending_year")
            .eq("status", "sending")
            .eq("delivery_accepted", True)
            .order("id")
            .limit(100)
        )
        if cursor:
            query = query.gt("id", cursor)
        rows = query.execute().data or []
        if not rows:
            return
        for row in rows:
            cursor = row["id"]
            kind = ("recurring" if row["entry_mode"] == "recurring"
                    else "scheduled" if row.get("scheduled_at") else "vault")
            try:
                mark_entries_complete(
                    client, row["user_id"], [cursor], row["delivery_claim"], kind,
                    row.get("recurring_pending_year") or 0,
                )
            except Exception:
                _record_error(f"Delivery confirmation pending for {cursor}")


def requeue_stale_sending_entries(client, now: datetime) -> int:
    cutoff = (now - timedelta(minutes=STALE_SENDING_LOCK_MINUTES)).isoformat()
    result = (
        client.table("vault_entries")
        .update({"status": "active", "delivery_claim": None})
        .eq("status", "sending")
        .eq("delivery_accepted", False)
        .lt("updated_at", cutoff)
        .execute()
    )
    return len(result.data or [])


def _annual_cycle(entry: dict, now: datetime) -> int | None:
    """Keep the same cycle across retries and the UTC year boundary."""
    if entry.get("entry_mode") != "recurring":
        return None
    scheduled = parse_iso(entry.get("scheduled_at"))
    if scheduled is None or scheduled > now:
        return None
    last = int(entry.get("last_sent_year") or 0)
    pending = entry.get("recurring_pending_year")
    years = (int(pending),) if pending is not None else (now.year, now.year - 1)
    for year in years:
        if year < scheduled.year or year <= last or year > now.year:
            continue
        day = min(scheduled.day, calendar.monthrange(year, scheduled.month)[1])
        due = scheduled.replace(year=year, day=day)
        if due <= now and (
            pending is not None or year == now.year or now - due <= timedelta(days=7)
        ):
            return year
    return None


def _is_due(entry: dict, kind: str, now: datetime) -> bool:
    recurring = entry.get("entry_mode", "standard") == "recurring"
    if recurring != (kind == "recurring"):
        return False
    if kind == "vault":
        return not entry.get("scheduled_at")
    if kind == "recurring":
        return _annual_cycle(entry, now) is not None
    scheduled = parse_iso(entry.get("scheduled_at"))
    return kind == "scheduled" and scheduled is not None and scheduled <= now


def _verify_entry(entry, profile, keys, server_secret):
    eid = entry["id"]
    encrypted_key = entry.get("signing_key_encrypted") or profile.get(
        "hmac_key_encrypted"
    )
    recipient = entry.get("recipient_email_encrypted") or ""
    if not encrypted_key or not entry.get("payload_encrypted"):
        raise ValueError("Missing verification data")

    def unwrap(ciphertext):
        if ciphertext.startswith("v2:"):
            return decrypt_with_server_secret(ciphertext, server_secret, profile["id"])
        return decrypt_with_server_secret(ciphertext, server_secret)

    if encrypted_key not in keys:
        keys[encrypted_key] = unwrap(encrypted_key)
    message = f"{entry['payload_encrypted']}|{recipient}"
    signature = entry.get("hmac_signature") or ""
    if signature.startswith("v2:"):
        message = (
            f"v2|{eid}|{entry['action_type']}|{entry['data_key_encrypted']}|{message}"
        )
        signature = signature[3:]
    expected = compute_hmac_signature(message, keys[encrypted_key])
    if not hmac.compare_digest(expected, signature):
        raise ValueError("Invalid entry signature")
    return unwrap


def _prepare_email(entry, profile, keys, server_secret, viewer_base_url, from_email):
    eid = entry["id"]
    unwrap = _verify_entry(entry, profile, keys, server_secret)
    recipient = entry.get("recipient_email_encrypted")
    if not recipient:
        raise ValueError("Missing recipient")
    address = unwrap(extract_server_ciphertext(recipient)).decode().strip()
    if not _EMAIL_RE.fullmatch(address) or len(address) > 254:
        raise ValueError("Invalid email")
    args = (
        address,
        eid,
        profile.get("sender_name") or "Afterword",
        entry.get("title") or "Untitled",
        build_viewer_link(viewer_base_url, eid),
    )
    if entry.get("is_zero_knowledge"):
        if entry.get("entry_mode") == "recurring":
            raise ValueError("Unsupported recurring entry")
        return build_zk_unlock_email_payload(*args, from_email)
    wrapped = extract_server_ciphertext(entry["data_key_encrypted"])
    key = unwrap(wrapped)
    if len(key) != 32:
        raise ValueError("Invalid data key")
    return build_unlock_email_payload(*args, base64.b64encode(key).decode(), from_email)


def _deliver(
    client,
    profile,
    entries,
    server_secret,
    resend_key,
    from_email,
    viewer_base_url,
    now,
    kind,
    fcm_ctx=None,
):
    """Each claim is fenced by a random token. Only committed deliveries count."""
    uid = profile["id"]
    token = str(uuid.uuid4())
    keys = {}
    failures = delivered = 0

    def notify(entry, action):
        if kind == "vault" and fcm_ctx:
            try:
                send_executed_push(
                    client,
                    uid,
                    entry["id"],
                    entry.get("title") or "Untitled",
                    fcm_ctx,
                    action=action,
                )
            except Exception:
                _record_warning(f"Execution push failed for {entry['id']}")

    for entry in entries:
        eid = entry.get("id")
        claimed = False
        verifying = False
        try:
            year = _annual_cycle(entry, now) if kind == "recurring" else now.year
            if year is None or (kind != "recurring" and not _is_due(entry, kind, now)):
                continue
            action = entry.get("action_type")
            if action not in ("send", "destroy") or (
                kind == "recurring" and action != "send"
            ):
                raise ValueError("Invalid delivery action")
            if action == "send" and _resend_quota_exhausted:
                # Even when we cannot call Resend, remember the due year before
                # midnight. CAS prevents attaching a retry to a newer revision.
                if kind == "recurring" and entry.get("recurring_pending_year") is None:
                    (client.table("vault_entries")
                     .update({"recurring_pending_year": year})
                     .eq("id", eid).eq("user_id", uid).eq("entry_mode", "recurring")
                     .eq("status", "active").eq("updated_at", entry["updated_at"])
                     .execute())
                continue
            claimed = claim_entry_for_sending(
                client, profile, entry, token, kind, year
            )
            if not claimed:
                continue
            verifying = True
            if action == "destroy":
                _verify_entry(entry, profile, keys, server_secret)
                verifying = False
                mark_entries_complete(client, uid, [eid], token, "destroy", now.year)
                _increment("entries_destroyed")
                notify(entry, action)
                continue
            payload = _prepare_email(
                entry, profile, keys, server_secret, viewer_base_url, from_email
            )
        except Exception as exc:
            if claimed:
                release_entry_lock(client, eid, token)
                if verifying:
                    failures += 1
            _record_error(
                f"Entry {eid} preserved during {kind} processing ({type(exc).__name__})"
            )
            continue

        # Isolate each recipient. A new due item, a rejected address or a
        # partial claim must never change another letter's retry identity.
        cycle = year if kind == "recurring" else 0
        digest = hashlib.sha256(eid.encode()).hexdigest()
        try:
            send_batch_emails(
                resend_key, [payload], idempotency_key=f"{kind}-{cycle}-{digest}",
            )
        except Exception as exc:
            _increment("emails_failed")
            _record_error(f"Delivery deferred for {eid} ({type(exc).__name__})")
            release_entry_lock(client, eid, token)
            continue
        _increment("emails_sent")
        try:
            mark_entries_complete(client, uid, [eid], token, kind, year)
        except Exception:
            # If the normal commit failed but the DB is reachable, retain the
            # receipt on this claim. Stale recovery must never requeue it.
            try:
                (client.table("vault_entries")
                 .update({"delivery_accepted": True})
                 .eq("id", eid).eq("user_id", uid)
                 .eq("status", "sending").eq("delivery_claim", token).execute())
            except Exception:
                _record_error(f"Could not persist provider receipt for {eid}")
            _record_error(f"Provider accepted {eid} but commit is uncertain for {uid}")
            continue
        delivered += 1
        _increment({
            "vault": "entries_delivered",
            "scheduled": "scheduled_delivered",
            "recurring": "recurring_sent",
        }[kind])
        notify(entry, "send")
    if failures:
        _try_send_tampering_notification(
            client=client,
            profile=profile,
            resend_key=resend_key,
            from_email=from_email,
            decryption_failures=failures,
            now=now,
        )
    return delivered


def process_expired_entries(
    client,
    profile,
    entries,
    server_secret,
    resend_key,
    from_email,
    viewer_base_url,
    fcm_ctx,
    now,
) -> tuple[bool, int]:
    count = sum(
        e.get("action_type") == "send" and e.get("entry_mode") != "recurring"
        for e in entries
    )
    sent = _deliver(
        client,
        profile,
        entries,
        server_secret,
        resend_key,
        from_email,
        viewer_base_url,
        now,
        "vault",
        fcm_ctx,
    )
    return sent > 0, count


def process_scheduled_entries(
    client,
    profile,
    entries,
    server_secret,
    resend_key,
    from_email,
    viewer_base_url,
    now,
) -> int:
    return _deliver(
        client,
        profile,
        entries,
        server_secret,
        resend_key,
        from_email,
        viewer_base_url,
        now,
        "scheduled",
    )


def process_recurring_entries(
    client,
    profile,
    entries,
    server_secret,
    resend_key,
    from_email,
    viewer_base_url,
    now,
) -> int:
    return _deliver(
        client,
        profile,
        entries,
        server_secret,
        resend_key,
        from_email,
        viewer_base_url,
        now,
        "recurring",
    )


def cleanup_sent_entries(client) -> None:
    # Bounded transactions keep deletion, history and object cleanup consistent.
    for _ in range(40):
        count = client.rpc("heartbeat_cleanup_sent", {}).execute().data
        if type(count) is not int or not 0 <= count <= 500:
            raise RuntimeError("Invalid cleanup result")
        _increment("entries_cleaned_up", count)
        if count < 500:
            return
    _record_warning("Cleanup backlog remains for next run")


def cleanup_bot_accounts(client, now: datetime) -> None:
    removed = client.rpc("heartbeat_cleanup_bots", {}).execute().data
    _increment("bots_cleaned_up", int(removed or 0))


def _build_downgrade_email(
    sender_name: str,
    had_audio: bool | None,
    had_recurring: bool = False,
    had_scheduled_clamped: bool = False,
    reason: str = "refund or expiration",
) -> tuple[str, str, str]:
    """Build downgrade notification email content.
    Returns (subject, text, html).
    """
    preserved = (
        "Your standard text vault entries are preserved"
        if had_audio is None or had_recurring
        else "All your existing vault entries are preserved"
    )
    text_preserved_line = (
        "- Your text vault entries are preserved\n" if had_audio else f"- {preserved}\n"
    )
    text_audio_line = (
        "- Audio vault entries have been removed (requires paid subscription)\n"
        if had_audio
        else ""
    )
    text_recurring_line = (
        "- Forever Letters (recurring annual deliveries) have been removed\n"
        if had_recurring
        else ""
    )
    text_scheduled_line = (
        "- Time Capsule delivery dates beyond 30 days have been moved to within 30 days\n"
        if had_scheduled_clamped
        else ""
    )
    subject = "Afterword — Subscription update"
    text = (
        f"Hi {sender_name},\n\n"
        f"Your Afterword subscription has been updated due to a {reason}. "
        "Your account has been reverted to the free tier.\n\n"
        "What this means:\n"
        "- Your timer has been reset to the default 30 days\n"
        "- Custom themes and styles have been reset to defaults\n"
        f"{text_preserved_line}"
        f"{text_audio_line}"
        f"{text_recurring_line}"
        f"{text_scheduled_line}"
        "\n\n"
        "You can continue using Afterword on the free tier, or "
        "resubscribe at any time to restore premium features.\n\n"
        "— The Afterword Team\n\n"
        "Afterword is a time-locked digital vault app. You are receiving "
        "this email because you have an Afterword account.\n\n"
        "To unsubscribe, reply to this email with subject 'Unsubscribe'."
    )
    safe_name = html_mod.escape(sender_name)
    html_preserved_li = (
        '<li style="margin-bottom:6px">Your text vault entries are preserved</li>'
        if had_audio
        else f'<li style="margin-bottom:6px">{preserved}</li>'
    )
    html_audio_li = (
        '<li style="margin-bottom:6px">Audio vault entries have been removed (requires paid subscription)</li>'
        if had_audio
        else ""
    )
    html_recurring_li = (
        '<li style="margin-bottom:6px">Forever Letters (recurring annual deliveries) have been removed</li>'
        if had_recurring
        else ""
    )
    html_scheduled_li = (
        '<li style="margin-bottom:6px">Time Capsule delivery dates beyond 30 days have been moved to within 30 days</li>'
        if had_scheduled_clamped
        else ""
    )
    html = (
        f'<p style="margin:0 0 16px">Hi {safe_name},</p>'
        f'<p style="margin:0 0 16px">Your Afterword subscription has been updated due to a {reason}. '
        "Your account has been reverted to the free tier.</p>"
        '<p style="margin:0 0 8px"><strong>What this means:</strong></p>'
        '<ul style="margin:0 0 16px;padding-left:20px;color:#333333">'
        '<li style="margin-bottom:6px">Your timer has been reset to the default 30 days</li>'
        '<li style="margin-bottom:6px">Custom themes and styles have been reset to defaults</li>'
        f"{html_preserved_li}"
        f"{html_audio_li}"
        f"{html_recurring_li}"
        f"{html_scheduled_li}"
        "</ul>"
        '<p style="margin:0 0 24px">You can continue using Afterword on the free tier, or '
        "resubscribe at any time to restore premium features.</p>"
        '<p style="margin:0;color:#666666;font-size:13px">&mdash; The Afterword Team</p>'
    )
    return subject, text, html


def verify_subscription_with_revenuecat(
    rc_api_secret: str,
    user_id: str,
    entitlement_id: str = REVENUECAT_ENTITLEMENT_ID,
) -> str | None:
    """Query RevenueCat REST API to get the authoritative subscription status.
    Returns 'free', 'pro', or 'lifetime'.  Returns None on API error so the
    caller can fall back to the DB value without incorrectly downgrading.
    This is the server-side safety net: even if the client never syncs and
    the webhook never fires, the heartbeat will catch subscription changes.
    """
    session = _get_http_session()
    url = f"https://api.revenuecat.com/v1/subscribers/{requests.utils.quote(user_id, safe='')}"
    try:
        resp = session.get(
            url,
            headers={
                "Authorization": f"Bearer {rc_api_secret}",
                "Content-Type": "application/json",
            },
            timeout=REQUEST_TIMEOUT_SECONDS,
            allow_redirects=False,
        )
    except Exception as exc:  # noqa: BLE001
        print(f"RC verify failed for {user_id}: {type(exc).__name__}")
        return None
    if resp.status_code != 200:
        return None
    try:
        entitlements = resp.json()["subscriber"]["entitlements"]
        if not isinstance(entitlements, dict):
            return None
        for key, ent in entitlements.items():
            if key.casefold() != entitlement_id.casefold():
                continue
            expires = ent["expires_date"]
            if expires is None:
                return "lifetime"
            expiry = parse_iso(expires)
            if expiry is None:
                return None
            if expiry <= datetime.now(timezone.utc):
                return "free"
            return (
                "lifetime"
                if "lifetime" in ent.get("product_identifier", "").lower()
                else "pro"
            )
        return "free"
    except (KeyError, ValueError, TypeError, AttributeError):
        return None


def handle_subscription_downgrade(
    client,
    profile: dict,
    active_entries: list[dict],
    resend_key: str,
    from_email: str,
    now: datetime,
) -> bool:
    """Handle a user whose subscription was downgraded (refund or non-renewal).
    Called when RevenueCat has already set subscription_status to 'free' but the
    profile still has pro/lifetime artifacts (custom timer, audio vaults, themes).
    Uses a ``downgrade_email_pending`` flag to guarantee the notification email
    is eventually delivered even if the first send attempt fails (transient
    network error, Resend rate-limit, etc.).  Previous versions wiped all
    premium indicators *before* attempting the email — if the email failed, the
    next heartbeat run could no longer detect that a downgrade had occurred and
    the email was permanently lost.
    Actions:
      1. Compose email content BEFORE any DB changes (needs current indicators)
      2. Reset timer_days to 30 (free default) — timer restarts fresh
      3. Reset last_check_in to now() — user gets full 30 days
      4. Clear warning timestamps
      5. Reset theme and soul fire to free defaults
      6. Delete all audio vault entries (audio requires pro/lifetime)
      7. Send notification email to user
      8. Clear downgrade_email_pending only on successful send
    """
    uid = profile["id"]
    email = profile.get("email")
    sender_name = profile.get("sender_name") or "Afterword"
    timer_days = int(profile.get("timer_days") or 30)
    downgrade_email_pending = profile.get("downgrade_email_pending", False)
    # Detect if downgrade handling is needed:
    # subscription_status is already 'free' (set by RevenueCat webhook),
    # but timer_days != 30 (custom timer) or custom theme/soul_fire is set
    selected_theme = profile.get("selected_theme")
    selected_soul_fire = profile.get("selected_soul_fire")
    has_custom_timer = timer_days != 30
    has_custom_theme = selected_theme not in FREE_THEMES
    has_custom_soul_fire = selected_soul_fire not in FREE_SOUL_FIRES
    active_audio_entries = [
        entry
        for entry in active_entries
        if (entry.get("data_type") or "").lower() == "audio"
    ]
    has_audio = bool(active_audio_entries)
    # Detect recurring (Forever Letters) entries
    has_recurring = any(
        (entry.get("entry_mode") or "standard") == "recurring"
        for entry in active_entries
    )
    # Detect scheduled entries beyond free tier max (30 days) that need clamping
    has_far_scheduled = any(
        e.get("scheduled_at")
        and e.get("entry_mode") != "recurring"
        and parse_iso(e["scheduled_at"]) > now + timedelta(days=30)
        for e in active_entries
    )
    has_pro_indicators = has_custom_timer or has_custom_theme or has_custom_soul_fire
    needs_revert = has_pro_indicators or has_audio or has_recurring or has_far_scheduled
    # ── Retry path: indicators already wiped by a previous run, but email ──
    # ── was never delivered.  The downgrade_email_pending flag persists    ──
    # ── across runs so we can retry until the email finally goes through. ──
    if not needs_revert and downgrade_email_pending:
        if email:
            subject, text, html = _build_downgrade_email(sender_name, had_audio=None)
            try:
                send_email(
                    resend_key,
                    from_email,
                    email,
                    subject,
                    text,
                    html,
                    idempotency_key=f"downgrade-{uid}-{now.date().isoformat()}",
                    preheader=f"Hi {sender_name}, your Afterword subscription has changed — here is what happened to your account.",
                )
                client.table("profiles").update(
                    {
                        "downgrade_email_pending": False,
                    }
                ).eq("id", uid).execute()
                print(f"Sent deferred downgrade notification to {uid}")
            except Exception as exc:  # noqa: BLE001
                print(
                    f"Deferred downgrade email still failing for {uid}: {type(exc).__name__}"
                )
        else:
            # No email address — clear the flag so we stop retrying
            client.table("profiles").update(
                {
                    "downgrade_email_pending": False,
                }
            ).eq("id", uid).execute()
        return False  # nothing was reverted, don't skip remaining passes
    # Nothing to revert and no pending email → user is already on free tier
    if not needs_revert:
        return False
    # ── Fresh downgrade: compose email BEFORE wiping indicators ──
    # Strong indicators: timer != 30 (impossible without pro) or audio entries
    # (impossible without pro/lifetime). Theme/soul_fire alone are weak signals
    # that can arise from bugs or testing — silently reset, no email.
    is_genuine_downgrade = (
        has_custom_timer or has_audio or has_recurring or has_far_scheduled
    )
    email_needed = bool(email) and is_genuine_downgrade
    email_content: tuple[str, str, str] | None = None
    if email_needed:
        email_content = _build_downgrade_email(
            sender_name,
            had_audio=has_audio,
            had_recurring=has_recurring,
            had_scheduled_clamped=has_far_scheduled,
        )
    # 1. Reset profile to free defaults
    applied = (
        client.rpc(
            "heartbeat_downgrade",
            {
                "p_user": uid,
                "p_version": profile["updated_at"],
                "p_notify": email_needed,
            },
        )
        .execute()
        .data
    )
    if applied is not True:
        return True  # Snapshot changed. Re-evaluate on the next scan.
    if email_content:
        subject, text, html = email_content
        try:
            send_email(
                resend_key,
                from_email,
                email,
                subject,
                text,
                html,
                idempotency_key=f"downgrade-{uid}-{now.date().isoformat()}",
                preheader=f"Hi {sender_name}, your Afterword subscription has changed — here is what happened to your account.",
            )
            # Email succeeded — clear the pending flag
            client.table("profiles").update(
                {
                    "downgrade_email_pending": False,
                }
            ).eq("id", uid).execute()
            print(f"Sent downgrade notification to {uid}")
        except Exception as exc:  # noqa: BLE001
            # Email failed — downgrade_email_pending stays True for retry
            print(
                f"Failed to send downgrade email to {uid}: {type(exc).__name__} — will retry next run"
            )
    _increment("downgrades_processed", 1)
    return True


ENTRY_FIELDS = (
    "id,user_id,title,action_type,data_type,status,payload_encrypted,recipient_email_encrypted,"
    "data_key_encrypted,hmac_signature,signing_key_encrypted,audio_file_path,is_zero_knowledge,"
    "scheduled_at,entry_mode,last_sent_year,recurring_pending_year,updated_at"
)


def _profile_entries(client, profiles, now):
    """Page by immutable ID. Fetch large encrypted fields only when needed."""
    owners = {p["id"]: p for p in profiles}
    grouped = {uid: [] for uid in owners}
    last_id = None
    while owners:
        query = (
            client.table("vault_entries")
            .select(
                "id,user_id,entry_mode,scheduled_at,data_type,action_type,last_sent_year,recurring_pending_year,updated_at"
            )
            .eq("status", "active")
            .in_("user_id", list(owners))
            .order("id")
            .limit(PAGE_SIZE)
        )
        if last_id:
            query = query.gt("id", last_id)
        batch = query.execute().data or []
        if not batch:
            break
        last_id = batch[-1]["id"]
        due = {}
        for entry in batch:
            profile = owners[entry["user_id"]]
            grouped[profile["id"]].append(entry)
            try:
                if entry["entry_mode"] == "recurring":
                    ready = _is_due(entry, "recurring", now)
                elif profile["status"] != "active":
                    continue
                elif profile["app_mode"] == "scheduled":
                    ready = _is_due(entry, "scheduled", now)
                else:
                    start = parse_iso(profile["last_check_in"])
                    ready = (
                        start
                        and now
                        >= build_timer_state(start, profile["timer_days"], now).deadline
                    )
                if ready:
                    due[entry["id"]] = entry
            except (ValueError, TypeError, OverflowError):
                _record_error(f"Invalid schedule for {entry['id']}")
        ids = list(due)
        for offset in range(0, len(ids), 100):
            remaining = set(ids[offset : offset + 100])
            while remaining:
                rows = (
                    client.table("vault_entries")
                    .select(ENTRY_FIELDS)
                    .eq("status", "active")
                    .in_("id", sorted(remaining))
                    .execute()
                    .data
                    or []
                )
                if not rows:
                    break
                for row in rows:
                    remaining.remove(row["id"])
                    snapshot = due[row["id"]]
                    if (
                        row["updated_at"] == snapshot["updated_at"]
                        and row["user_id"] == snapshot["user_id"]
                    ):
                        snapshot.update(row)
    return grouped


def _process_profile(
    client, profile, entries, now, secret, resend, sender, viewer, fcm
):
    uid = profile["id"]
    if profile.get("deletion_requested_at"):
        return
    active = profile["status"] == "active"
    paid = is_paid(profile["subscription_status"])
    if active and not paid:
        if handle_subscription_downgrade(client, profile, entries, resend, sender, now):
            return
    elif paid and profile.get("downgrade_email_pending"):
        (
            client.table("profiles")
            .update({"downgrade_email_pending": False})
            .eq("id", uid)
            .eq("subscription_status", profile["subscription_status"])
            .execute()
        )
    if not entries:
        return
    due = [e for e in entries if "payload_encrypted" in e]
    if paid and due:
        process_recurring_entries(
            client, profile, due, secret, resend, sender, viewer, now
        )
    if not active:
        return
    if profile["app_mode"] == "scheduled":
        if due:
            process_scheduled_entries(
                client, profile, due, secret, resend, sender, viewer, now
            )
        return
    if not any(e["entry_mode"] == "standard" for e in entries):
        return
    start = parse_iso(profile["last_check_in"])
    if not start or profile["app_mode"] != "vault":
        raise ValueError("Missing check-in or unknown mode")
    timer = build_timer_state(start, profile["timer_days"], now)
    if now >= timer.deadline:
        process_expired_entries(
            client, profile, due, secret, resend, sender, viewer, fcm, now
        )
        return

    def mark(field):
        (
            client.table("profiles")
            .update({field: now.isoformat()})
            .eq("id", uid)
            .eq("last_check_in", profile["last_check_in"])
            .eq("status", "active")
            .execute()
        )

    # After an outage only send the most urgent applicable push.
    if fcm:
        stage = None
        if now >= timer.push_33_at:
            if should_send_push_33(profile, timer, now):
                stage = "33"
        elif should_send_push_66(profile, timer, now):
            stage = "66"
        if stage:
            try:
                if send_warning_push(
                    client,
                    uid,
                    profile.get("sender_name") or "Afterword",
                    timer.deadline,
                    fcm,
                    now_utc=now,
                    remaining_fraction=timer.remaining_fraction,
                    push_stage=f"warning_{stage}",
                ):
                    mark(f"push_{stage}_sent_at")
            except Exception:
                _record_warning(f"Push delivery failed for {uid}")
    if profile.get("email") and should_send_24h_warning_email(profile, timer, now):
        send_warning_email(
            profile,
            timer.deadline,
            resend,
            sender,
            remaining_fraction=timer.remaining_fraction,
        )
        mark("warning_sent_at")


def _reconcile_subscriptions(client, rc_secret, deadline):
    """Webhook is primary. Check the oldest records first within a bounded budget."""
    if not rc_secret:
        _record_warning("RevenueCat reconciliation disabled")
        return
    candidates = (
        client.table("profiles")
        .select("id,subscription_status,updated_at,rc_checked_at,rc_pending")
        .or_("rc_pending.eq.true,subscription_status.in.(pro,lifetime)")
        .order("rc_pending", desc=True)
        .order("rc_checked_at", nullsfirst=True)
        .order("id")
        .limit(200)
        .execute()
        .data
        or []
    )
    failures = 0
    for profile in candidates:
        if time.monotonic() >= deadline:
            break
        now = datetime.now(timezone.utc)
        checked = parse_iso(profile["rc_checked_at"])
        if not profile["rc_pending"] and checked and now - checked < timedelta(hours=6):
            break
        status = verify_subscription_with_revenuecat(rc_secret, profile["id"])
        _increment("rc_verifications")
        if status is None:
            _record_warning("Subscription lookup inconclusive, keeping existing plan")
            failures += 1
            if failures >= 3:
                break
            time.sleep(RC_VERIFY_RATE_LIMIT_DELAY)
            continue
        failures = 0
        client.rpc(
            "heartbeat_record_plan",
            {
                "p_user": profile["id"],
                "p_version": profile["updated_at"],
                "p_status": status,
            },
        ).execute()
        time.sleep(RC_VERIFY_RATE_LIMIT_DELAY)


def _drain_audio_cleanup(client):
    for _ in range(20):
        rows = client.rpc("heartbeat_audio_candidates", {}).execute().data or []
        if not rows:
            break
        paths = [row["path"] for row in rows]
        client.storage.from_(AUDIO_BUCKET).remove(paths)
        client.table("audio_cleanup").delete().in_("path", paths).execute()


def main() -> int:
    global _resend_quota_exhausted, _log_buffer
    _reset_metrics()
    _resend_quota_exhausted = False
    _log_buffer = _TeeWriter(sys.stdout)
    sys.stdout = _log_buffer
    try:
        return _run()
    finally:
        sys.stdout = _log_buffer._original
        _log_buffer = None


def _run() -> int:
    url = get_env("SUPABASE_URL")
    key = get_env("SUPABASE_SERVICE_ROLE_KEY")
    secret = get_env("SERVER_SECRET")
    resend = get_env("RESEND_API_KEY")
    sender = get_env("RESEND_FROM_EMAIL")
    viewer = get_env("VIEWER_BASE_URL")
    if not url.startswith("https://") or not viewer.startswith("https://"):
        raise ValueError("Supabase and viewer URLs must use HTTPS")
    client = create_client(url, key)
    run_started_at = datetime.now(timezone.utc).isoformat()
    start_time = time.monotonic()
    processed_profiles = processed_entries = 0
    fcm = build_fcm_context(os.getenv("FIREBASE_SERVICE_ACCOUNT_JSON", ""))
    minted = start_time
    reconcile_accepted(client)
    requeue_stale_sending_entries(client, datetime.now(timezone.utc))
    workers = max(1, min(16, int(os.getenv("HEARTBEAT_WORKERS") or "8")))

    def work(profile):
        try:
            if not hasattr(_local, "client"):
                _local.client = create_client(url, key)
            _process_profile(
                _local.client,
                profile,
                grouped[profile["id"]],
                now,
                secret,
                resend,
                sender,
                viewer,
                dict(fcm) if fcm else None,
            )
        except Exception as exc:
            _record_error(
                f"Processing failed for {profile['id']} ({type(exc).__name__})"
            )

    stopped = False
    with ThreadPoolExecutor(max_workers=workers) as pool:
        for state in ("active", "inactive"):
            for batch in iter_active_profiles(client, status=state):
                if time.monotonic() - start_time > MAX_RUNTIME_SECONDS:
                    stopped = True
                    _record_error("Runtime limit reached before scan completed")
                    break
                if (
                    fcm
                    and time.monotonic() - minted > 2700
                    and refresh_fcm_access_token(fcm)
                ):
                    minted = time.monotonic()
                now = datetime.now(timezone.utc)
                grouped = _profile_entries(client, batch, now)
                # Drain each page before advancing. Memory and queued work stay bounded.
                list(pool.map(work, batch))
                processed_profiles += len(batch)
                processed_entries += sum(map(len, grouped.values()))
            if stopped:
                break
    for task in (
        lambda: cleanup_sent_entries(client),
        lambda: _drain_audio_cleanup(client),
        lambda: client.rpc("heartbeat_finalize_accounts", {}).execute(),
        lambda: cleanup_bot_accounts(client, datetime.now(timezone.utc)),
        lambda: _reconcile_subscriptions(
            client,
            os.getenv("REVENUECAT_API_SECRET"),
            min(start_time + 780, time.monotonic() + 240),
        ),
    ):
        try:
            task()
        except Exception as exc:
            _record_error(f"Maintenance failed ({type(exc).__name__})")
    elapsed_total = time.monotonic() - start_time
    reason = (
        "timeout"
        if stopped
        else "partial"
        if _metrics["errors"] or _resend_quota_exhausted
        else "completed"
    )
    print(
        f"Heartbeat {reason}: {processed_profiles} profiles, {processed_entries} entries, {elapsed_total:.1f}s"
    )
    try:
        client.table("heartbeat_runs").insert(
            {
                "started_at": run_started_at,
                "completed_at": datetime.now(timezone.utc).isoformat(),
                "runtime_seconds": round(elapsed_total, 1),
                "profiles_processed": processed_profiles,
                "entries_seen": processed_entries,
                "emails_sent": _metrics["emails_sent"],
                "emails_failed": _metrics["emails_failed"],
                "pushes_sent": _metrics["pushes_sent"],
                "pushes_failed": _metrics["pushes_failed"],
                "entries_delivered": _metrics["entries_delivered"],
                "entries_destroyed": _metrics["entries_destroyed"],
                "entries_cleaned_up": _metrics["entries_cleaned_up"],
                "bots_cleaned_up": _metrics["bots_cleaned_up"],
                "recurring_sent": _metrics["recurring_sent"],
                "scheduled_delivered": _metrics["scheduled_delivered"],
                "downgrades_processed": _metrics["downgrades_processed"],
                "rc_verifications": _metrics["rc_verifications"],
                "errors": json.dumps(_metrics["errors"][-50:]),
                "warnings": json.dumps(_metrics["warnings"][-50:]),
                "cleanup_stats": json.dumps(
                    {
                        "entries_cleaned_up": _metrics["entries_cleaned_up"],
                        "bots_cleaned_up": _metrics["bots_cleaned_up"],
                    }
                ),
                "resend_quota_exhausted": _resend_quota_exhausted,
                "exit_reason": reason,
                "stdout_log": _log_buffer.getvalue()[-100000:] if _log_buffer else "",
            }
        ).execute()
    except Exception as _db_exc:
        _record_error(
            f"Failed to store heartbeat run summary: {type(_db_exc).__name__}"
        )
        return 1
    try:
        cutoff_90d = (datetime.now(timezone.utc) - timedelta(days=90)).isoformat()
        client.table("heartbeat_runs").delete().lt("started_at", cutoff_90d).execute()
    except Exception as _purge_exc:
        print(f"Failed to purge old heartbeat runs: {type(_purge_exc).__name__}")
    return 0 if reason == "completed" else 1


def is_transient_error_message(message: str) -> bool:
    lowered = message.lower()
    return any(
        token in lowered
        for token in (
            "500",
            "502",
            "503",
            "504",
            "429",
            "connectionerror",
            "timeout",
            "temporar",
            "network",
        )
    )


if __name__ == "__main__":
    _RETRY_DELAYS = [15, 45]
    for _attempt in range(3):
        try:
            sys.exit(main())
        except Exception as exc:  # noqa: BLE001
            _err = str(exc)
            _transient = is_transient_error_message(_err)
            if _transient and _attempt < 2:
                print(
                    f"Transient error (attempt {_attempt + 1}/3), retrying in {_RETRY_DELAYS[_attempt]}s: {type(exc).__name__}"
                )
                time.sleep(_RETRY_DELAYS[_attempt])
            else:
                print(f"Heartbeat failed: {type(exc).__name__}")
                sys.exit(1)
