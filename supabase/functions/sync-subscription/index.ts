/**
 * sync-subscription Edge Function
 *
 * Receives RevenueCat webhook events and updates profiles.subscription_status
 * in real-time. This closes the "refund + uninstall" gap where the client SDK
 * never fires because the app was deleted.
 *
 * RevenueCat webhook docs:
 *   https://www.revenuecat.com/docs/integrations/webhooks
 *
 * Supported event types:
 *   INITIAL_PURCHASE, RENEWAL, PRODUCT_CHANGE  → re-evaluate entitlements
 *   CANCELLATION, EXPIRATION, BILLING_ISSUE_DETECTED → re-evaluate
 *   SUBSCRIBER_ALIAS                            → ignored (no status change)
 *   NON_RENEWING_PURCHASE                       → re-evaluate (lifetime)
 *   UNCANCELLATION                              → re-evaluate
 *   REFUND (RevenueCat custom, via EXPIRATION with cancel_reason)
 *
 * Auth: Webhook is authenticated via a shared secret in the Authorization
 * header. RevenueCat sends: "Bearer <REVENUECAT_WEBHOOK_SECRET>".
 *
 * Required Supabase secrets:
 *   REVENUECAT_WEBHOOK_SECRET  – shared secret configured in RC dashboard
 *   REVENUECAT_API_SECRET      – RC secret API key (sk_...) for subscriber lookup
 *   REVENUECAT_ENTITLEMENT_ID  – e.g. "AfterWord Pro" (optional, defaults)
 *
 * Already available in Edge Functions:
 *   SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY
 */

import { resolvePlan } from "../_shared/subscription.ts";

declare const Deno: {
  env: { get(name: string): string | undefined };
  serve: (handler: (req: Request) => Response | Promise<Response>) => void;
};

const OUTBOUND_TIMEOUT_MS = 10_000;

interface RevenueCatWebhookEvent {
  api_version: string;
  event: {
    type: string;
    app_user_id: string;
    aliases?: string[];
    transferred_from?: string[];
    transferred_to?: string[];
    original_app_user_id?: string;
    product_id?: string;
    entitlement_ids?: string[];
    period_type?: string;
    purchased_at_ms?: number;
    expiration_at_ms?: number;
    environment?: string;
    store?: string;
    cancel_reason?: string;
    is_trial_conversion?: boolean;
  };
}

interface RevenueCatSubscriber {
  subscriber: {
    entitlements: Record<
      string,
      { expires_date: string | null; product_identifier: string }
    >;
    subscriptions: Record<string, unknown>;
    non_subscriptions: Record<string, unknown[]>;
  };
}

async function fetchWithTimeout(
  input: string,
  init: RequestInit,
  timeoutMs = OUTBOUND_TIMEOUT_MS,
): Promise<Response> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    return await fetch(input, { ...init, signal: controller.signal });
  } finally {
    clearTimeout(timer);
  }
}

function jsonResponse(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

/**
 * Determine subscription status by querying RevenueCat REST API.
 * This is the same logic as verify-subscription but without JWT auth
 * (since this is a server-to-server webhook, not a client call).
 */
async function resolveSubscriptionStatus(
  rcSecret: string,
  entitlementId: string,
  appUserId: string,
): Promise<string> {
  const rcRes = await fetchWithTimeout(
    `https://api.revenuecat.com/v1/subscribers/${encodeURIComponent(appUserId)}`,
    {
      headers: {
        Authorization: `Bearer ${rcSecret}`,
        "Content-Type": "application/json",
      },
    },
  );

  if (!rcRes.ok) {
    throw new Error(`RevenueCat API ${rcRes.status}`);
  }

  const rcData = (await rcRes.json()) as RevenueCatSubscriber;
  return resolvePlan(rcData, entitlementId);
}

/**
 * Update the user's subscription_status in Supabase via service_role RPC.
 */
async function updateSubscriptionStatus(
  supabaseUrl: string,
  serviceRoleKey: string,
  userId: string,
  newStatus: string,
): Promise<void> {
  const rpcRes = await fetchWithTimeout(
    `${supabaseUrl}/rest/v1/rpc/edge_set_subscription_status`,
    {
      method: "POST",
      headers: {
        apikey: serviceRoleKey,
        Authorization: `Bearer ${serviceRoleKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        target_user_id: userId,
        new_status: newStatus,
      }),
    },
  );

  if (!rpcRes.ok) {
    throw new Error(`Supabase RPC ${rpcRes.status}`);
  }
}

// Event types that don't require a status re-evaluation
const IGNORED_EVENTS = new Set([
  "SUBSCRIBER_ALIAS",
  "TEST",
]);

Deno.serve(async (req: Request) => {
  // Only accept POST
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204 });
  }
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  // ── 1. Read secrets ──
  const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  const webhookSecret = Deno.env.get("REVENUECAT_WEBHOOK_SECRET") || "";
  const rcSecret = Deno.env.get("REVENUECAT_API_SECRET") || "";
  const entitlementId = Deno.env.get("REVENUECAT_ENTITLEMENT_ID") || "AfterWord Pro";

  if (!supabaseUrl || !serviceRoleKey) {
    return jsonResponse({ error: "Supabase secrets not configured" }, 500);
  }
  if (!webhookSecret) {
    return jsonResponse({ error: "REVENUECAT_WEBHOOK_SECRET not configured" }, 500);
  }
  if (!rcSecret) {
    return jsonResponse({ error: "REVENUECAT_API_SECRET not configured" }, 500);
  }

  // ── 2. Verify webhook authorization ──
  // RevenueCat sends: Authorization: Bearer <secret>
  const authHeader = req.headers.get("authorization") || "";
  const providedSecret = authHeader.startsWith("Bearer ")
    ? authHeader.slice(7).trim()
    : authHeader.trim();

  if (!providedSecret || providedSecret !== webhookSecret) {
    return jsonResponse({ error: "Unauthorized" }, 401);
  }

  // ── 3. Parse webhook payload ──
  let payload: RevenueCatWebhookEvent;
  try {
    payload = (await req.json()) as RevenueCatWebhookEvent;
  } catch {
    return jsonResponse({ error: "Invalid JSON body" }, 400);
  }

  const event = payload?.event;
  if (event?.type && IGNORED_EVENTS.has(event.type)) {
    return jsonResponse({ status: "ignored", event_type: event.type });
  }
  const validId = (id: unknown): id is string =>
    typeof id === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id);
  if (event?.type === "TRANSFER") {
    if (!Array.isArray(event.transferred_to) || !Array.isArray(event.transferred_from)) {
      return jsonResponse({ error: "Missing transfer accounts" }, 400);
    }
    const ids = new Set([...event.transferred_to, ...event.transferred_from].filter(validId));
    // The two arrays can have different lengths and contain anonymous aliases.
    // Recheck both sides independently, even if an earlier lookup failed.
    let failed = false;
    for (const id of ids) {
      try {
        const plan = await resolveSubscriptionStatus(rcSecret, entitlementId, id);
        await updateSubscriptionStatus(supabaseUrl, serviceRoleKey, id, plan);
      } catch {
        failed = true;
      }
    }
    return failed ? jsonResponse({ error: "Transfer verification incomplete" }, 502)
      : jsonResponse({ status: "verified", accounts: ids.size });
  }
  if (!event || !event.type || typeof event.app_user_id !== "string" || !event.app_user_id) {
    return jsonResponse({ error: "Missing event data" }, 400);
  }

  const eventType = event.type;
  const candidateIds = new Set([event.app_user_id, event.original_app_user_id,
    ...(Array.isArray(event.aliases) ? event.aliases : [])].filter(validId));
  if (!candidateIds.size) return jsonResponse({ status: "skipped", event_type: eventType });
  for (const id of candidateIds) {
    let status;
    try {
      status = await resolveSubscriptionStatus(rcSecret, entitlementId, id);
    } catch {
      return jsonResponse({ error: "RevenueCat lookup failed" }, 502);
    }
    try {
      await updateSubscriptionStatus(supabaseUrl, serviceRoleKey, id, status);
      return jsonResponse({ status, event_type: eventType, app_user_id: id });
    } catch {
      console.error("[sync-subscription] Could not update candidate");
    }
  }
  return jsonResponse({ error: "Database update failed for all candidate IDs" }, 500);
});
