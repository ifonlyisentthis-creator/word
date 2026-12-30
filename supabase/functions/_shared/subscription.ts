// Reject inconclusive provider responses. A downgrade can erase paid content.
export function resolvePlan(data: unknown, entitlementId: string, now = Date.now()) {
  const subscriber = (data as { subscriber?: { entitlements?: unknown } })?.subscriber;
  const entitlements = subscriber?.entitlements;
  if (!entitlements || typeof entitlements !== "object" || Array.isArray(entitlements)) {
    throw new Error("Invalid entitlement response");
  }
  for (const [id, item] of Object.entries(entitlements)) {
    if (id.toLowerCase() !== entitlementId.toLowerCase()) continue;
    if (!item || typeof item !== "object") throw new Error("Invalid entitlement");
    if (item.expires_date === null) return "lifetime";
    if (typeof item.expires_date !== "string" || !Number.isFinite(Date.parse(item.expires_date))) {
      throw new Error("Invalid entitlement expiry");
    }
    if (Date.parse(item.expires_date) <= now) return "free";
    return String(item.product_identifier ?? "").toLowerCase().includes("lifetime")
      ? "lifetime" : "pro";
  }
  return "free";
}
