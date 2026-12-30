import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";
import { createHmac } from "node:crypto";
import { resolvePlan } from "../../supabase/functions/_shared/subscription.ts";

const uid = "754cd147-a042-491a-9467-5bf94f0f54c7";
const env = {
  SUPABASE_URL: "https://fixture.invalid",
  SUPABASE_ANON_KEY: "fixture",
  SUPABASE_SERVICE_ROLE_KEY: "mock",
  SERVER_SECRET: "synthetic-test-secret",
  REVENUECAT_API_SECRET: "mock",
  REVENUECAT_WEBHOOK_SECRET: "test-webhook",
};
async function handler(name) {
  let serve;
  globalThis.Deno = { env: { get: key => env[key] }, serve: fn => { serve = fn; } };
  await import("../../supabase/functions/" + name + "/index.ts");
  return (body, token = "user") => serve(new Request("https://fixture.invalid", {
    method: "POST", body: JSON.stringify(body),
    headers: { authorization: "Bearer " + token, "content-type": "application/json" },
  }));
}

test("metadata authenticates encryption and binds decryption to the account and stored entry", async t => {
  const call = await handler("metadata-crypto");
  let account = null;
  let signingKey, stored;
  t.mock.method(globalThis, "fetch", async url => {
    if (url.endsWith("/user")) return Response.json({id:account});
    if (url.includes("/profiles?")) return Response.json([{hmac_key_encrypted:signingKey}]);
    if (url.includes("/vault_entries?")) return Response.json([{recipient_email_encrypted:stored}]);
    throw Error("Unexpected request");
  });
  const body = {op:"encrypt_text",plaintext:"recipient@example.org"};
  assert.equal((await call(body)).status, 401);
  account = uid;
  assert.equal((await call({...body, plaintext:"a".repeat(8300)})).status, 413);
  const key = Buffer.alloc(32, 9);
  const makeKey = async () => (await (await call({op:"encrypt_bytes",bytes_b64:key.toString("base64")})).json()).ciphertext;
  signingKey = await makeKey();
  const {ciphertext} = await (await call(body)).json();
  assert.ok(ciphertext.startsWith("v2:"));
  const dec = {op:"decrypt_text",ciphertext,proof_b64:createHmac("sha256",key).update(ciphertext).digest("base64")};
  assert.equal((await call(dec)).status, 403);
  stored = JSON.stringify({server:ciphertext});
  assert.equal((await call({...dec,proof_b64:"AAAA"})).status, 403);
  assert.deepEqual(await (await call(dec)).json(), {plaintext:body.plaintext});
  account = "another-account";
  signingKey = await makeKey();
  assert.equal((await call(dec)).status, 400);
});

test("only the configured entitlement determines access", () => {
  const plan = items => resolvePlan({subscriber:{entitlements:items}}, "AfterWord Pro");
  assert.equal(plan({unrelated:{expires_date:null,product_identifier:"lifetime"}}), "free");
  assert.equal(plan({"afterword pro":{expires_date:null}}), "lifetime");
  assert.equal(plan({"afterword pro":{expires_date:"2099-12-10T00:00:00Z"}}), "pro");
  assert.equal(plan({"afterword pro":{expires_date:"2020-01-01T00:00:00Z"}}), "free");
  assert.throws(() => plan({"AfterWord Pro":{expires_date:"bad"}}));
  assert.throws(() => resolvePlan({}, "AfterWord Pro"));
});

test("subscription checks never write an unverified or malformed plan", async t => {
  const call = await handler("verify-subscription");
  const webhook = await handler("sync-subscription");
  const previous = "00000000-0000-4000-8000-000000000001";
  let writes = 0;
  const changes = [];
  let provider = {};
  t.mock.method(globalThis, "fetch", async (url, request) => {
    if (url.endsWith("/user")) return Response.json({id:uid});
    if (url.endsWith(previous)) return Response.json({subscriber:{entitlements:{}}});
    if (url.includes("revenuecat.com")) return Response.json(provider);
    if (url.endsWith("/edge_set_subscription_status")) {
      changes.push(JSON.parse(request.body));
      writes++;
      return new Response(null,{status:204});
    }
    throw Error("Unexpected request");
  });
  assert.equal((await call({})).status,502);
  const event = {event:{type:"RENEWAL",app_user_id:uid}};
  assert.equal((await webhook(event,"wrong")).status,401);
  assert.equal((await webhook(event,"test-webhook")).status,502);
  assert.equal(writes,0);
  provider = {subscriber:{entitlements:{"AfterWord Pro":{expires_date:"2099-01-01T00:00:00Z"}}}};
  assert.equal((await webhook(event,"test-webhook")).status,200);
  assert.equal((await call({user_id:"ignored"})).status,200);
  assert.equal(writes,2);
  assert.deepEqual(changes,Array(2).fill({target_user_id:uid,new_status:"pro"}));
  const transfer = {event:{type:"TRANSFER",transferred_to:[uid],transferred_from:["anonymous",previous,previous]}};
  assert.equal((await webhook(transfer,"test-webhook")).status,200);
  assert.deepEqual(changes.slice(2),[{target_user_id:uid,new_status:"pro"},{target_user_id:previous,new_status:"free"}]);
});

test("the viewer only fetches released entries and decrypts locally", async () => {
  const elements = new Map();
  const element = () => ({value:"", classList:{add(){},remove(){}},children:[],
    addEventListener(){},appendChild(child){this.children.push(child);}});
  const document = {createElement:element,getElementById(id) {
    if (!elements.has(id)) elements.set(id,element());
    return elements.get(id);
  }};
  const key = Buffer.alloc(32, 38);
  const nonce = Buffer.alloc(12, 9);
  const aesKey = await crypto.subtle.importKey("raw", key, "AES-GCM", false, ["encrypt"]);
  const data = Buffer.from(await crypto.subtle.encrypt({name:"AES-GCM",iv:nonce},aesKey,Buffer.from("private text")));
  const payload = [nonce,data.subarray(0,-16),data.subarray(-16)].map(b=>b.toString("base64")).join(".");
  let state = "unavailable";
  let hits = 0;
  const ctx = { document, URLSearchParams, URL, AbortSignal, crypto, atob, TextDecoder, Blob,
    window:{location:{search:"?entry="+uid},addEventListener(){},
      AFTERWORD_VIEWER_CONFIG:{supabaseUrl:env.SUPABASE_URL,supabaseAnonKey:"anon"}},
    async fetch(url, request) {
      hits++;
      assert.equal(request.body, JSON.stringify({entry_id:uid}));
      assert.equal(request.cache,"no-store");
      if (url.pathname.endsWith("status")) return Response.json({state});
      return Response.json({id:uid,status:"sent",title:"Test",data_type:"text",payload_encrypted:payload});
    }};
  runInNewContext(readFileSync("viewer/app.js","utf8"),ctx);
  const input = elements.get("security-key");
  input.value = key.toString("base64");
  await ctx.unlock();
  assert.equal(hits,1);
  state = "available";
  input.value = Buffer.alloc(32).toString("base64");
  await ctx.unlock();
  assert.match(elements.get("status").textContent,/Unable to decrypt/);
  input.value = key.toString("base64");
  await ctx.unlock();
  assert.equal(elements.get("status").textContent,"Vault unlocked.");
  assert.equal(elements.get("result-body").children.at(-1).textContent,"private text");
  assert.equal(input.value,"");
});
