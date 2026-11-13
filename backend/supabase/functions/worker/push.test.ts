// Run: node --test backend/supabase/functions/worker/  (Node 23+ runs TypeScript directly)
import { test } from "node:test";
import assert from "node:assert/strict";
import { apnsPayload, apnsSender, type PreparedPush, pushHandler, type PushMessage, type PushSender, type PushStore,
  type SendResult } from "./push.ts";
import type { OutboxRow } from "./worker.ts";

const row: OutboxRow = { id: "job-1", dedupe_key: "k", kind: "push", payload: {}, attempts: 1 };
const ready: PreparedPush = {
  deliver: true, type: "chat_activity", event_id: "ev-1", title: "Beach volleyball",
  tokens: [
    { installation_id: "phone-a", platform: "ios", token: "tok-a" },
    { installation_id: "phone-b", platform: "ios", token: "tok-b" },
    { installation_id: "pixel", platform: "android", token: "tok-c" },
  ],
};

function fakes(prepared: PreparedPush, results: Record<string, SendResult | Error>) {
  const sent: { token: string; message: PushMessage }[] = [];
  const removed: string[] = [];
  const store: PushStore = {
    async prepare() { return prepared; },
    async unregistered(installationId, token) { removed.push(`${installationId}/${token}`); },
  };
  const ios: PushSender = {
    platform: "ios",
    async send(token, message) {
      sent.push({ token, message });
      const result = results[token] ?? { status: "sent" };
      if (result instanceof Error) throw result;
      return result;
    },
  };
  return { store, ios, sent, removed };
}

test("a push goes to every iOS token with a generic key and no text", async () => {
  const { store, ios, sent } = fakes(ready, {});
  await pushHandler(store, [ios])(row);
  assert.deepEqual(sent.map((s) => s.token), ["tok-a", "tok-b"], "android is skipped without a sender");
  assert.deepEqual(sent[0].message, {
    bodyKey: "push.chat_activity", title: "Beach volleyball", eventId: "ev-1", type: "chat_activity", collapseId: "job-1",
  });
});

test("nothing is sent when the database says the push is no longer wanted", async () => {
  const { store, ios, sent } = fakes({ deliver: false, reason: "not_eligible" }, {});
  await pushHandler(store, [ios])(row);
  assert.equal(sent.length, 0);
});

test("an unregistered token is removed and the job still succeeds", async () => {
  const { store, ios, removed } = fakes(ready, { "tok-a": { status: "unregistered" } });
  await pushHandler(store, [ios])(row);
  assert.deepEqual(removed, ["phone-a/tok-a"]);
});

test("a transient failure fails the job for a retry after trying every token", async () => {
  const { store, ios, sent } = fakes(ready, { "tok-a": new Error("socket hang up") });
  await assert.rejects(pushHandler(store, [ios])(row), /1 of 3 failed: socket hang up/);
  assert.equal(sent.length, 2);
});

test("unknown types fall back to a generic text", async () => {
  const { store, ios, sent } = fakes({ ...ready, type: "something_new" }, {});
  await pushHandler(store, [ios])(row);
  assert.equal(sent[0].message.bodyKey, "push.generic");
});

test("the APNs payload has a title, a key and the event reference only", () => {
  assert.deepEqual(apnsPayload({ bodyKey: "push.reminder_2h", title: "Football", eventId: "ev-1", type: "reminder_2h", collapseId: "j" }), {
    aps: { alert: { title: "Football", "loc-key": "push.reminder_2h" }, sound: "default", "thread-id": "ev-1" },
    event_id: "ev-1", type: "reminder_2h",
  });
});

async function testKey(): Promise<{ pem: string; publicKey: CryptoKey }> {
  const pair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey));
  const body = btoa(String.fromCharCode(...der)).replace(/(.{64})/g, "$1\n");
  return { pem: `-----BEGIN PRIVATE KEY-----\n${body}\n-----END PRIVATE KEY-----\n`, publicKey: pair.publicKey };
}

function fromBase64url(text: string): Uint8Array {
  const base64 = text.replace(/-/g, "+").replace(/_/g, "/");
  return Uint8Array.from(atob(base64.padEnd(base64.length + ((4 - (base64.length % 4)) % 4), "=")), (c) => c.charCodeAt(0));
}

test("APNs requests are signed with the key and map the answers", async () => {
  const { pem, publicKey } = await testKey();
  const requests: { url: string; init: RequestInit }[] = [];
  const answers = [
    new Response(null, { status: 200 }),
    new Response(JSON.stringify({ reason: "BadDeviceToken" }), { status: 400 }),
    new Response(JSON.stringify({ reason: "Unregistered" }), { status: 410 }),
    new Response(JSON.stringify({ reason: "TooManyRequests" }), { status: 429 }),
  ];
  const fetcher = (async (url: string, init: RequestInit) => {
    requests.push({ url, init });
    return answers.shift()!;
  }) as unknown as typeof fetch;
  const sender = apnsSender({ keyId: "KEY123", teamId: "TEAM456", privateKey: pem, bundleId: "app.sporthop.dev", sandbox: true },
    fetcher, () => 1_700_000_000_000);
  const message: PushMessage = { bodyKey: "push.generic", title: "T", eventId: "e", type: "x", collapseId: "job-1" };

  assert.deepEqual(await sender.send("abc", message), { status: "sent" });
  assert.deepEqual(await sender.send("abc", message), { status: "unregistered" });
  assert.deepEqual(await sender.send("abc", message), { status: "unregistered" });
  assert.deepEqual(await sender.send("abc", message), { status: "retry", error: "APNs 429 TooManyRequests" });

  const first = requests[0];
  assert.equal(first.url, "https://api.sandbox.push.apple.com/3/device/abc");
  const headers = first.init.headers as Record<string, string>;
  assert.equal(headers["apns-topic"], "app.sporthop.dev");
  assert.equal(headers["apns-collapse-id"], "job-1");
  const [header, claims, signature] = headers.authorization.replace("bearer ", "").split(".");
  assert.deepEqual(JSON.parse(new TextDecoder().decode(fromBase64url(header))), { alg: "ES256", kid: "KEY123" });
  assert.deepEqual(JSON.parse(new TextDecoder().decode(fromBase64url(claims))), { iss: "TEAM456", iat: 1_700_000_000 });
  assert.ok(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey, fromBase64url(signature),
    new TextEncoder().encode(`${header}.${claims}`)), "signature verifies");
  assert.equal((requests[1].init.headers as Record<string, string>).authorization, headers.authorization, "token is reused");
});
