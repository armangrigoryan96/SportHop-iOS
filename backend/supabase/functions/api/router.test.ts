// Run: node --test backend/supabase/functions/api/  (Node 23+ runs TypeScript directly)
import { test } from "node:test";
import assert from "node:assert/strict";
import { jpeg } from "./jpeg_fixture.ts";
import { CIPHER_PREFIX, decryptText, importMessageKey } from "./message_crypto.ts";
import { type Backend, handle, lastAuthenticatedAt, MAX_BODY_BYTES, type RpcResult, textRejection } from "./router.ts";

const NOW = new Date("2026-11-05T12:00:00Z");
const nowSeconds = NOW.getTime() / 1000;
const messageKey = await importMessageKey(btoa(String.fromCharCode(...new Uint8Array(32).fill(7))));

function fakeBackend(results: Record<string, RpcResult> = {}, authAt = nowSeconds) {
  const calls: { fn: string; args: Record<string, unknown>; token: string | null }[] = [];
  const files = new Map<string, Uint8Array>();
  const removed: string[] = [];
  const backend: Backend = {
    async verifyToken(token) {
      if (token === "mfa") return { userId: "u1", claims: { aal: "aal2", amr: [{ method: "totp", timestamp: authAt }] } };
      return token === "good" ? { userId: "u1", claims: { aal: "aal1", amr: [{ method: "otp", timestamp: authAt }] } } : null;
    },
    async rpc(fn, args, token) {
      calls.push({ fn, args, token });
      return results[fn] ?? { data: { fn } };
    },
    async serviceRpc(fn, args) {
      calls.push({ fn, args, token: "service" });
      return results[fn] ?? { data: { fn } };
    },
    async signOutEverywhere(token) {
      calls.push({ fn: "signOutEverywhere", args: {}, token });
    },
    photos: {
      async uploadUrl(key) { return `https://upload/${key}`; },
      async download(key) { return files.get(key) ?? null; },
      async upload(key, bytes) { files.set(key, bytes); },
      async remove(keys) { removed.push(...keys); keys.forEach((k) => files.delete(k)); },
      async signedUrl(key, seconds) {
        if (key.endsWith(".thumb.jpg") && !files.has(key)) throw new Error("Object not found");
        return `https://signed/${key}?ttl=${seconds}`;
      },
      async thumbnail(bytes) { return bytes.length ? new TextEncoder().encode("thumb") : null; },
    },
    adminOrigins: ["http://localhost:5180"],
    messageKey,
  };
  return { backend, calls, files, removed };
}

function request(method: string, path: string, init: { token?: string; body?: string; headers?: Record<string, string> } = {}) {
  const headers: Record<string, string> = { ...init.headers };
  if (init.token) headers.Authorization = `Bearer ${init.token}`;
  return new Request(`https://x.supabase.co/functions/v1/api${path}`, { method, headers, body: init.body });
}

async function send(backend: Backend, req: Request) {
  const response = await handle(req, backend, () => NOW);
  return { status: response.status, body: await response.json() };
}

test("config is public and wrapped in {data}", async () => {
  const { backend, calls } = fakeBackend({ api_config: { data: { cities: [] } } });
  const { status, body } = await send(backend, request("GET", "/v1/config"));
  assert.equal(status, 200);
  assert.deepEqual(body, { data: { cities: [] } });
  assert.equal(calls[0].token, null);
});

test("protected routes need a valid session", async () => {
  const { backend, calls } = fakeBackend();
  for (const token of [undefined, "expired"]) {
    const { status, body } = await send(backend, request("GET", "/v1/me", { token }));
    assert.equal(status, 401);
    assert.equal(body.error.code, "UNAUTHENTICATED");
    assert.ok(body.request_id);
  }
  assert.equal(calls.length, 0);
});

test("/v1/me calls the database as the user", async () => {
  const { backend, calls } = fakeBackend();
  const { status } = await send(backend, request("GET", "/v1/me", { token: "good" }));
  assert.equal(status, 200);
  assert.deepEqual(calls[0], { fn: "api_me", args: {}, token: "good" });
});

test("database errors keep their status, code and field errors", async () => {
  const error = { status: 400, code: "VALIDATION", message: "Invalid", field_errors: { display_name: "too_short" } };
  const { backend } = fakeBackend({ api_me_update_onboarding: { error } });
  const { status, body } = await send(backend,
    request("PATCH", "/v1/me/onboarding", { token: "good", body: '{"display_name":"A"}' }));
  assert.equal(status, 400);
  assert.deepEqual(body.error, { code: "VALIDATION", message: "Invalid", field_errors: { display_name: "too_short" } });
});

test("onboarding body must be a JSON object of limited size", async () => {
  const { backend, calls } = fakeBackend();
  for (const body of ["[1]", "not json", JSON.stringify({ about: "x".repeat(MAX_BODY_BYTES) })]) {
    const result = await send(backend, request("PATCH", "/v1/me/onboarding", { token: "good", body }));
    assert.equal(result.status, 400);
  }
  assert.equal(calls.length, 0);
});

test("device unregister validates the installation id", async () => {
  const { backend, calls } = fakeBackend();
  assert.equal((await send(backend, request("DELETE", "/v1/me/devices/abc", { token: "good" }))).status, 404);
  assert.equal((await send(backend, request("DELETE", "/v1/me/devices/3F2A9C1E-0000-4000-8000-000000000001",
    { token: "good" }))).status, 200);
  assert.deepEqual(calls[0].args, { p_installation_id: "3F2A9C1E-0000-4000-8000-000000000001" });
});

test("analytics works for guests but rejects a bad token", async () => {
  const { backend, calls } = fakeBackend();
  const body = '{"events":[]}';
  assert.equal((await send(backend, request("POST", "/v1/analytics/events", { body }))).status, 200);
  assert.equal(calls[0].token, null);
  assert.equal((await send(backend, request("POST", "/v1/analytics/events", { token: "expired", body }))).status, 401);
});

test("linking another method needs a recent sign-in", async () => {
  const fresh = fakeBackend({}, nowSeconds - 60).backend;
  const ok = await send(fresh, request("POST", "/v1/me/identities/link-check", { token: "good" }));
  assert.equal(ok.status, 200);
  assert.equal(ok.body.data.allowed, true);

  const stale = fakeBackend({}, nowSeconds - 3600).backend;
  const denied = await send(stale, request("POST", "/v1/me/identities/link-check", { token: "good" }));
  assert.equal(denied.status, 403);
  assert.equal(denied.body.error.code, "REAUTHENTICATION_REQUIRED");
});

test("amr parsing ignores malformed entries", () => {
  assert.equal(lastAuthenticatedAt({}), null);
  assert.equal(lastAuthenticatedAt({ amr: [{ method: "oauth" }, null, { timestamp: 5 }, { timestamp: 9 }] }), 9);
});

test("unknown routes and transport failures use the error envelope", async () => {
  const { backend } = fakeBackend();
  assert.equal((await send(backend, request("GET", "/v1/nope"))).status, 404);
  const failing: Backend = { ...backend, rpc: async () => { throw new Error("db down"); } };
  const { status, body } = await send(failing, request("GET", "/v1/config"));
  assert.equal(status, 503);
  assert.equal(body.error.code, "TEMPORARILY_UNAVAILABLE");
});

test("profile edit and member profile call the database as the user", async () => {
  const { backend, calls } = fakeBackend();
  const id = "0b7c2a52-6f0e-4a59-9d55-2a8f3c1e9b10";
  assert.equal((await send(backend, request("PATCH", "/v1/me/profile", { token: "good", body: '{"about":"hi"}' }))).status, 200);
  assert.equal((await send(backend, request("GET", `/v1/profiles/${id}`, { token: "good" }))).status, 200);
  assert.deepEqual(calls, [
    { fn: "api_me_update_profile", args: { payload: { about: "hi" } }, token: "good" },
    { fn: "api_profile", args: { p_profile_id: id }, token: "good" },
  ]);
});

test("member profile needs a session and a UUID", async () => {
  const { backend, calls } = fakeBackend();
  assert.equal((await send(backend, request("GET", "/v1/profiles/0b7c2a52-6f0e-4a59-9d55-2a8f3c1e9b10"))).status, 401);
  assert.equal((await send(backend, request("GET", "/v1/profiles/not-a-uuid", { token: "good" }))).status, 404);
  assert.equal(calls.length, 0);
});

const UPLOAD = "11111111-1111-4111-8111-111111111111";
const PHOTO = "22222222-2222-4222-8222-222222222222";

test("upload intent returns a one-time URL and never the storage key", async () => {
  const { backend, removed } = fakeBackend({
    api_photo_upload_intent: { data: { upload_id: UPLOAD, slot: 1 }, storage: { upload_key: "u1/a.jpg", remove_keys: ["u1/old.jpg"] } },
  });
  const { status, body } = await send(backend, request("POST", "/v1/me/photos/upload-intent", { token: "good", body: '{"slot":1}' }));
  assert.equal(status, 200);
  assert.deepEqual(body.data, { upload_id: UPLOAD, slot: 1, upload_url: "https://upload/u1/a.jpg", content_type: "image/jpeg" });
  assert.equal(JSON.stringify(body).includes("storage"), false);
  assert.deepEqual(removed, ["u1/old.jpg", "u1/old.thumb.jpg"]);
});

test("finalize strips metadata, then commits with the service role", async () => {
  const { backend, calls, files, removed } = fakeBackend({
    api_photo_upload_key: { data: { upload_id: UPLOAD }, storage: { key: "u1/a.jpg" } },
    photo_commit_upload: { data: { photos: [] }, storage: { remove_keys: ["u1/replaced.jpg"] } },
  });
  files.set("u1/a.jpg", jpeg({ exif: true }));
  const { status } = await send(backend, request("POST", `/v1/me/photos/${UPLOAD}/finalize`, { token: "good" }));
  assert.equal(status, 200);
  const stored = files.get("u1/a.jpg")!;
  assert.equal(Buffer.from(stored).includes(Buffer.from("Exif")), false);
  assert.deepEqual(calls.at(-1), { fn: "photo_commit_upload", args: { p_upload_id: UPLOAD, p_owner_id: "u1" }, token: "service" });
  assert.equal(new TextDecoder().decode(files.get("u1/a.thumb.jpg")), "thumb", "an avatar thumbnail is stored next to it");
  assert.deepEqual(removed, ["u1/replaced.jpg", "u1/replaced.thumb.jpg"]);
});

test("finalize rejects a bad file, discards the upload and removes it", async () => {
  const { backend, calls, files, removed } = fakeBackend({
    api_photo_upload_key: { data: { upload_id: UPLOAD }, storage: { key: "u1/a.jpg" } },
  });
  files.set("u1/a.jpg", new TextEncoder().encode("<svg/>"));
  const { status, body } = await send(backend, request("POST", `/v1/me/photos/${UPLOAD}/finalize`, { token: "good" }));
  assert.equal(status, 400);
  assert.equal(body.error.code, "INVALID_IMAGE");
  assert.ok(calls.some((c) => c.fn === "photo_discard_upload"));
  assert.ok(!calls.some((c) => c.fn === "photo_commit_upload"));
  assert.deepEqual(removed, ["u1/a.jpg", "u1/a.thumb.jpg"]);
});

test("finalize without an uploaded file answers 409", async () => {
  const { backend } = fakeBackend({ api_photo_upload_key: { data: {}, storage: { key: "u1/none.jpg" } } });
  const { status, body } = await send(backend, request("POST", `/v1/me/photos/${UPLOAD}/finalize`, { token: "good" }));
  assert.equal(status, 409);
  assert.equal(body.error.code, "UPLOAD_MISSING");
});

test("photo view gives a signed URL valid for five minutes", async () => {
  const { backend } = fakeBackend({ api_photo_access: { data: { id: PHOTO }, storage: { key: "u2/p.jpg" } } });
  const { status, body } = await send(backend, request("GET", `/v1/photos/${PHOTO}`, { token: "good" }));
  assert.equal(status, 200);
  assert.equal(body.data.url, "https://signed/u2/p.jpg?ttl=300");
  assert.equal(body.data.expires_at, new Date(NOW.getTime() + 300_000).toISOString());
});

test("photo view with size=thumb gives the thumbnail, or the full photo when there is none", async () => {
  const { backend, files } = fakeBackend({ api_photo_access: { data: { id: PHOTO }, storage: { key: "u2/p.jpg" } } });
  const old = await send(backend, request("GET", `/v1/photos/${PHOTO}?size=thumb`, { token: "good" }));
  assert.equal(old.body.data.url, "https://signed/u2/p.jpg?ttl=300");
  files.set("u2/p.thumb.jpg", new Uint8Array([1]));
  const thumb = await send(backend, request("GET", `/v1/photos/${PHOTO}?size=thumb`, { token: "good" }));
  assert.equal(thumb.body.data.url, "https://signed/u2/p.thumb.jpg?ttl=300");
});

test("photo view hidden from others answers 404 without a URL", async () => {
  const { backend } = fakeBackend({ api_photo_access: { error: { status: 404, code: "NOT_FOUND", message: "Photo not found" } } });
  const { status, body } = await send(backend, request("GET", `/v1/photos/${PHOTO}`, { token: "good" }));
  assert.equal(status, 404);
  assert.equal(body.data, undefined);
});

test("delete and reorder call the database and remove the deleted file", async () => {
  const { backend, calls, removed } = fakeBackend({ api_photo_delete: { data: {}, storage: { remove_keys: ["u1/p.jpg"] } } });
  assert.equal((await send(backend, request("DELETE", `/v1/me/photos/${PHOTO}`, { token: "good" }))).status, 200);
  assert.equal((await send(backend, request("PATCH", "/v1/me/photos/order", { token: "good", body: `{"photo_ids":["${PHOTO}"]}` }))).status, 200);
  assert.deepEqual(removed, ["u1/p.jpg", "u1/p.thumb.jpg"]);
  assert.deepEqual(calls.at(-1), { fn: "api_photos_reorder", args: { p_photo_ids: [PHOTO] }, token: "good" });
});

test("event search works for guests, passes typed filters and keeps next_cursor", async () => {
  const { backend, calls } = fakeBackend({ api_events_search: { data: [], next_cursor: "abc" } as RpcResult });
  const { status, body } = await send(backend, request("GET",
    "/v1/events?city=tbilisi&from=2026-11-10&to=2026-11-16&sport=football,tennis&beginner=true&available=false" +
    "&price=free&language=en&bbox=41.6,44.7,41.8,44.9&view=map"));
  assert.equal(status, 200);
  assert.deepEqual(body, { data: [], next_cursor: "abc" });
  assert.equal(calls[0].token, null);
  assert.deepEqual(calls[0].args.p, {
    city: "tbilisi", from: "2026-11-10", to: "2026-11-16", sports: ["football", "tennis"], language: "en",
    price: "free", view: "map", beginner: true, available: false,
    bbox: { min_lat: 41.6, min_lng: 44.7, max_lat: 41.8, max_lng: 44.9 },
  });
});

test("event search rejects malformed filters before the database", async () => {
  const { backend, calls } = fakeBackend();
  const { status, body } = await send(backend, request("GET",
    "/v1/events?city=tbilisi&from=2026-02-31&beginner=yes&bbox=1,2,3&lat=41.7&radius_km=2.5"));
  assert.equal(status, 400);
  assert.deepEqual(body.error.field_errors, {
    from: "not_a_date", beginner: "not_a_boolean", bbox: "invalid", near: "lat_lng_radius_required",
  });
  assert.equal(calls.length, 0);
});

test("event details pass the session when present and reject a bad token", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const { backend, calls } = fakeBackend();
  assert.equal((await send(backend, request("GET", `/v1/events/${id}`))).status, 200);
  assert.equal((await send(backend, request("GET", `/v1/events/${id}`, { token: "good" }))).status, 200);
  assert.equal((await send(backend, request("GET", `/v1/events/${id}`, { token: "expired" }))).status, 401);
  assert.equal((await send(backend, request("GET", "/v1/events/not-a-uuid"))).status, 404);
  assert.deepEqual(calls.map((c) => [c.args.p_event_id, c.token]), [[id, null], [id, "good"]]);
});

test("event authoring routes need a session and call the database as the host", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const key = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
  const { backend, calls } = fakeBackend();
  const routes: [string, string, string?][] = [
    ["POST", "/v1/events", '{"title":"Sunday football"}'],
    ["GET", `/v1/events/${id}/edit`],
    ["PATCH", `/v1/events/${id}`, '{"expected_version":2,"title":"Sunday football"}'],
    ["POST", `/v1/events/${id}/publish`, '{"expected_version":2}'],
    ["POST", `/v1/events/${id}/cancel`, '{"reason":"Rain"}'],
    ["DELETE", `/v1/events/${id}`],
    ["GET", "/v1/me/events?section=hosting"],
    ["GET", "/v1/venues?city_id=tbilisi&q=park"],
    ["GET", "/v1/me/events?section=past&cursor=abc"],
    ["PATCH", `/v1/events/${id}/attendance`, `{"user_id":"${key}","attendance":"no_show"}`],
    ["POST", `/v1/events/${id}/feedback`, '{"answer":"yes"}'],
    ["POST", `/v1/events/${id}/duplicate`, "{}"],
  ];
  for (const [method, path, body] of routes) {
    const headers = { "Idempotency-Key": key };
    assert.equal((await send(backend, request(method, path, { body, headers }))).status, 401, `${method} ${path} needs a session`);
    assert.equal((await send(backend, request(method, path, { token: "good", body, headers }))).status, 200, `${method} ${path}`);
  }
  assert.deepEqual(calls.map((c) => [c.fn, c.args, c.token]), [
    ["api_event_create", { payload: { title: "Sunday football" }, p_idempotency_key: key }, "good"],
    ["api_event_edit", { p_event_id: id }, "good"],
    ["api_event_update", { p_event_id: id, payload: { expected_version: 2, title: "Sunday football" } }, "good"],
    ["api_event_publish", { p_event_id: id, p_expected_version: 2 }, "good"],
    ["api_event_cancel", { p_event_id: id, p_reason: "Rain" }, "good"],
    ["api_event_delete", { p_event_id: id }, "good"],
    ["api_me_events", { p_section: "hosting", p_cursor: null }, "good"],
    ["api_venues", { p_city_id: "tbilisi", p_q: "park" }, "good"],
    ["api_me_events", { p_section: "past", p_cursor: "abc" }, "good"],
    ["api_event_attendance", { p_event_id: id, p_user_id: key, p_attendance: "no_show" }, "good"],
    ["api_event_feedback", { p_event_id: id, p_answer: "yes" }, "good"],
    ["api_event_duplicate", { p_event_id: id, p_idempotency_key: key }, "good"],
  ]);
});

test("attendance needs a member UUID, duplicate an idempotency key", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const { backend, calls } = fakeBackend();
  const mark = await send(backend, request("PATCH", `/v1/events/${id}/attendance`, { token: "good", body: '{"user_id":"x","attendance":"attended"}' }));
  assert.equal(mark.status, 400);
  assert.equal(mark.body.error.field_errors.user_id, "invalid");
  const copy = await send(backend, request("POST", `/v1/events/${id}/duplicate`, { token: "good", body: "{}" }));
  assert.equal(copy.status, 400);
  assert.equal(calls.length, 0);
});

test("create needs a UUID idempotency key; wrong methods are not found", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const { backend, calls } = fakeBackend();
  for (const headers of [{}, { "Idempotency-Key": "retry-1" }]) {
    const { status, body } = await send(backend, request("POST", "/v1/events", { token: "good", body: "{}", headers }));
    assert.equal(status, 400);
    assert.equal(body.error.code, "VALIDATION");
  }
  assert.equal((await send(backend, request("GET", `/v1/events/${id}/publish`, { token: "good" }))).status, 404);
  assert.equal((await send(backend, request("POST", `/v1/events/${id}/edit`, { token: "good", body: "{}" }))).status, 404);
  const bad = await send(backend, request("POST", `/v1/events/${id}/publish`, { token: "good", body: '{"expected_version":"2"}' }));
  assert.equal(bad.status, 400);
  assert.equal(calls.length, 0);
});

test("joining routes need a session and pass the path and body to the database", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const user = "66666666-7777-4888-8999-aaaaaaaaaaaa";
  const { backend, calls } = fakeBackend();
  const routes: [string, string, string?][] = [
    ["POST", `/v1/events/${id}/requests`, '{"note":"Hi!"}'],
    ["GET", `/v1/events/${id}/requests`],
    ["POST", `/v1/events/${id}/members/${user}/decision`, '{"decision":"remove","reason":"No show"}'],
    ["POST", `/v1/events/${id}/leave`],
    ["GET", `/v1/events/${id}/payments`],
    ["PATCH", `/v1/events/${id}/payments/${user}`, '{"status":"participant_reported"}'],
  ];
  for (const [method, path, body] of routes) {
    assert.equal((await send(backend, request(method, path, { body }))).status, 401, `${method} ${path} needs a session`);
    assert.equal((await send(backend, request(method, path, { token: "good", body }))).status, 200, `${method} ${path}`);
  }
  assert.deepEqual(calls.map((c) => [c.fn, c.args]), [
    ["api_event_request", { p_event_id: id, p_note: "Hi!" }],
    ["api_event_requests", { p_event_id: id }],
    ["api_event_decision", { p_event_id: id, p_user_id: user, p_decision: "remove", p_reason: "No show" }],
    ["api_event_leave", { p_event_id: id }],
    ["api_event_payments", { p_event_id: id }],
    ["api_event_payment_update", { p_event_id: id, p_user_id: user, p_status: "participant_reported" }],
  ]);
});

test("chat routes need a session and pass cursors, text and settings to the database", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const key = "66666666-7777-4888-9999-000000000000";
  const { backend, calls } = fakeBackend();
  const routes: [string, string, string?][] = [
    ["GET", "/v1/me/chats"],
    ["GET", `/v1/events/${id}/messages`],
    ["GET", `/v1/events/${id}/messages?before=41`],
    ["GET", `/v1/events/${id}/messages?after=7`],
    ["POST", `/v1/events/${id}/messages`, `{"text":"See you at 7","client_message_id":"${key}"}`],
    ["DELETE", `/v1/messages/${key}`],
    ["POST", `/v1/messages/${key}/hide`, "{}"],
    ["PATCH", `/v1/events/${id}/chat-read`, '{"last_read_sequence":12}'],
    ["PATCH", `/v1/events/${id}/chat-mute`, '{"muted":true}'],
    // Ticket 24 private chats, ticket 25 edit and reactions.
    ["GET", `/v1/events/${id}/messages?member=${key}`],
    ["POST", `/v1/events/${id}/messages`, `{"text":"Hi","client_message_id":"${key}","member_id":"${key}"}`],
    ["PATCH", `/v1/events/${id}/chat-read`, `{"last_read_sequence":3,"member_id":"${key}"}`],
    ["PATCH", `/v1/messages/${key}`, '{"text":"See you at 8"}'],
    ["PUT", `/v1/messages/${key}/reaction`, '{"emoji":"👍"}'],
    ["PUT", `/v1/messages/${key}/reaction`, '{"emoji":null}'],
  ];
  for (const [method, path, body] of routes) {
    assert.equal((await send(backend, request(method, path, { body }))).status, 401, `${method} ${path} needs a session`);
    assert.equal((await send(backend, request(method, path, { token: "good", body }))).status, 200, `${method} ${path}`);
  }
  // Texts leave encrypted (ticket 26); the rest of the call is compared as it was.
  for (const call of calls.filter((c) => "p_body" in c.args)) {
    assert.ok(String(call.args.p_body).startsWith(CIPHER_PREFIX));
    assert.equal(await decryptText(messageKey, String(call.args.p_body)), call.args.p_text);
    delete call.args.p_body;
  }
  assert.deepEqual(calls.map((c) => [c.fn, c.args, c.token]), [
    ["api_me_chats", {}, "good"],
    ["api_event_messages", { p_event_id: id, p_before: null, p_after: null, p_member: null }, "good"],
    ["api_event_messages", { p_event_id: id, p_before: 41, p_after: null, p_member: null }, "good"],
    ["api_event_messages", { p_event_id: id, p_before: null, p_after: 7, p_member: null }, "good"],
    ["api_event_message_send", { p_event_id: id, p_text: "See you at 7", p_client_id: key, p_member: null }, "good"],
    ["api_message_delete", { p_message_id: key }, "good"],
    ["api_message_hide", { p_message_id: key }, "good"],
    ["api_chat_read", { p_event_id: id, p_sequence: 12, p_member: null }, "good"],
    ["api_chat_mute", { p_event_id: id, p_muted: true }, "good"],
    ["api_event_messages", { p_event_id: id, p_before: null, p_after: null, p_member: key }, "good"],
    ["api_event_message_send", { p_event_id: id, p_text: "Hi", p_client_id: key, p_member: key }, "good"],
    ["api_chat_read", { p_event_id: id, p_sequence: 3, p_member: key }, "good"],
    ["api_message_edit", { p_message_id: key, p_text: "See you at 8" }, "good"],
    ["api_message_react", { p_message_id: key, p_emoji: "👍" }, "good"],
    ["api_message_react", { p_message_id: key, p_emoji: null }, "good"],
  ]);
});

test("chat routes reject bad cursors, client IDs and settings before the database", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const { backend, calls } = fakeBackend();
  const bad: [string, string, string?][] = [
    ["GET", `/v1/events/${id}/messages?before=abc`],
    ["POST", `/v1/events/${id}/messages`, '{"text":"hi","client_message_id":"retry-1"}'],
    ["PATCH", `/v1/events/${id}/chat-read`, '{"last_read_sequence":-1}'],
    ["PATCH", `/v1/events/${id}/chat-mute`, '{"muted":"yes"}'],
    ["GET", `/v1/events/${id}/messages?member=bob`],
    ["PATCH", `/v1/events/${id}/chat-read`, '{"last_read_sequence":1,"member_id":7}'],
    ["PUT", `/v1/messages/${id}/reaction`, '{"emoji":5}'],
  ];
  for (const [method, path, body] of bad) {
    assert.equal((await send(backend, request(method, path, { token: "good", body }))).status, 400, `${method} ${path}`);
  }
  assert.equal(calls.length, 0);
});

test("notification routes need a session and pass the body and cursor to the database", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const { backend, calls } = fakeBackend({
    api_me_notifications: { data: [], next_cursor: "abc", unread_count: 3 } as RpcResult,
  });
  const routes: [string, string, string?][] = [
    ["POST", "/v1/me/devices", '{"installation_id":"install-1","platform":"ios","token":"t0k"}'],
    ["GET", "/v1/me/notifications?cursor=abc"],
    ["PATCH", "/v1/me/notifications/read", `{"ids":["${id}"]}`],
    ["PATCH", "/v1/me/notifications/read", "{}"],
    ["GET", "/v1/me/notification-settings"],
    ["PATCH", "/v1/me/notification-settings", '{"reminders":false}'],
  ];
  for (const [method, path, body] of routes) {
    assert.equal((await send(backend, request(method, path, { body }))).status, 401, `${method} ${path} needs a session`);
    assert.equal((await send(backend, request(method, path, { token: "good", body }))).status, 200, `${method} ${path}`);
  }
  assert.deepEqual(calls.map((c) => [c.fn, c.args, c.token]), [
    ["api_me_register_device", { p_installation_id: "install-1", p_platform: "ios", p_token: "t0k" }, "good"],
    ["api_me_notifications", { p_cursor: "abc" }, "good"],
    ["api_me_notifications_read", { p_ids: [id] }, "good"],
    ["api_me_notifications_read", { p_ids: null }, "good"],
    ["api_me_notification_settings", {}, "good"],
    ["api_me_update_notification_settings", { payload: { reminders: false } }, "good"],
  ]);
  const page = await send(backend, request("GET", "/v1/me/notifications", { token: "good" }));
  assert.deepEqual(page.body, { data: [], next_cursor: "abc", unread_count: 3 });
});

test("people routes need a session and pass filters, cursor and the invitee to the database", async () => {
  const event = "11111111-2222-4333-8444-555555555555";
  const user = "66666666-7777-4888-8999-000000000000";
  const { backend, calls } = fakeBackend({ api_city_people: { data: [], next_cursor: "abc" } as RpcResult });
  const routes: [string, string, string?][] = [
    ["PUT", "/v1/me/people", '{"visible":true,"city_id":"tbilisi"}'],
    ["GET", "/v1/cities/tbilisi/people?cursor=abc&sport_id=football&level=beginner&when=now"],
    ["GET", "/v1/cities/tbilisi/people"],
    ["POST", `/v1/events/${event}/invites`, `{"user_id":"${user}"}`],
  ];
  for (const [method, path, body] of routes) {
    assert.equal((await send(backend, request(method, path, { body }))).status, 401, `${method} ${path} needs a session`);
    assert.equal((await send(backend, request(method, path, { token: "good", body }))).status, 200, `${method} ${path}`);
  }
  assert.deepEqual(calls.map((c) => [c.fn, c.args]), [
    ["api_me_update_people", { payload: { visible: true, city_id: "tbilisi" } }],
    ["api_city_people", { p_city_id: "tbilisi", p_cursor: "abc", p_sport_id: "football", p_level: "beginner", p_when: "now" }],
    ["api_city_people", { p_city_id: "tbilisi", p_cursor: null, p_sport_id: null, p_level: null, p_when: null }],
    ["api_event_invite", { p_event_id: event, p_user_id: user }],
  ]);
  const page = await send(backend, request("GET", "/v1/cities/tbilisi/people", { token: "good" }));
  assert.deepEqual(page.body, { data: [], next_cursor: "abc" });
  const bad = await send(backend, request("POST", `/v1/events/${event}/invites`, { token: "good", body: '{"user_id":"x"}' }));
  assert.equal(bad.status, 400);
});

test("marking read rejects ids that are not UUIDs before the database", async () => {
  const { backend, calls } = fakeBackend();
  for (const body of ['{"ids":"all"}', '{"ids":["nope"]}', '{"ids":[1]}']) {
    assert.equal((await send(backend, request("PATCH", "/v1/me/notifications/read", { token: "good", body }))).status, 400, body);
  }
  assert.equal(calls.length, 0);
});

test("safety routes need a session and pass targets and reasons to the database", async () => {
  const { backend, calls } = fakeBackend();
  const id = "33333333-3333-4333-8333-333333333333";
  const routes: [string, string, string?][] = [
    ["POST", "/v1/reports", `{"target_type":"message","target_id":"${id}","reason":"spam","explanation":"ads"}`],
    ["GET", "/v1/me/reports"],
    ["GET", "/v1/me/blocks"],
    ["POST", `/v1/me/blocks/${id}`],
    ["DELETE", `/v1/me/blocks/${id}`],
  ];
  for (const [method, path, body] of routes) {
    assert.equal((await send(backend, request(method, path, { body }))).status, 401, `${method} ${path} needs a session`);
    assert.equal((await send(backend, request(method, path, { token: "good", body }))).status, 200, `${method} ${path}`);
  }
  assert.deepEqual(calls.map((c) => [c.fn, c.args, c.token]), [
    ["api_report_create", { p_target_type: "message", p_target_id: id, p_reason: "spam", p_explanation: "ads" }, "good"],
    ["api_me_reports", {}, "good"],
    ["api_me_blocks", {}, "good"],
    ["api_block", { p_user_id: id }, "good"],
    ["api_unblock", { p_user_id: id }, "good"],
  ]);
  const bad = await send(backend, request("POST", "/v1/reports", { token: "good", body: '{"target_type":"user","target_id":"nope","reason":"spam"}' }));
  assert.equal(bad.status, 400);
  assert.equal(calls.length, 5);
});

test("deleting the account needs a recent sign-in, then revokes every session", async () => {
  const stale = fakeBackend({}, nowSeconds - 11 * 60);
  const refused = await send(stale.backend, request("POST", "/v1/me/delete-account", { token: "good" }));
  assert.equal(refused.status, 403);
  assert.equal(refused.body.error.code, "REAUTHENTICATION_REQUIRED");
  assert.equal(stale.calls.length, 0);

  const { backend, calls } = fakeBackend({ account_deletion_request: { data: { state: "deletion_requested" } } });
  assert.equal((await send(backend, request("POST", "/v1/me/delete-account"))).status, 401);
  const done = await send(backend, request("POST", "/v1/me/delete-account", { token: "good" }));
  assert.equal(done.status, 200);
  assert.deepEqual(done.body, { data: { state: "deletion_requested" } });
  assert.deepEqual(calls.map((c) => [c.fn, c.args, c.token]), [
    ["account_deletion_request", { p_user_id: "u1" }, "service"],
    ["signOutEverywhere", {}, "good"],
  ]);
});

test("moderator routes need a session with a second factor", async () => {
  const { backend, calls } = fakeBackend();
  assert.equal((await send(backend, request("GET", "/v1/admin/me"))).status, 401);
  const weak = await send(backend, request("GET", "/v1/admin/me", { token: "good" }));
  assert.equal(weak.status, 403);
  assert.equal(weak.body.error.code, "MFA_REQUIRED");
  assert.equal(calls.length, 0);
  assert.equal((await send(backend, request("GET", "/v1/admin/me", { token: "mfa" }))).status, 200);
  assert.deepEqual(calls[0], { fn: "api_admin_me", args: {}, token: "mfa" });
});

test("moderator routes pass ids, reasons and cases to the database", async () => {
  const { backend, calls } = fakeBackend();
  const id = "33333333-3333-4333-8333-333333333333";
  const rid = "44444444-4444-4444-8444-444444444444";
  const decision = `{"reason":"spam","report_id":"${rid}"}`;
  const routes: [string, string, string?][] = [
    ["GET", "/v1/admin/reports?state=closed"],
    ["GET", "/v1/admin/users?q=ann"],
    ["GET", "/v1/admin/photos?state=pending"],
    ["GET", "/v1/admin/metrics?days=7"],
    ["GET", `/v1/admin/actions?target_id=${id}`],
    ["GET", `/v1/admin/reports/${rid}`],
    ["POST", `/v1/admin/reports/${rid}/close`, '{"note":"done"}'],
    ["GET", `/v1/admin/users/${id}`],
    ["GET", `/v1/admin/events/${id}`],
    ["POST", `/v1/admin/messages/${id}/remove`, decision],
    ["POST", `/v1/admin/events/${id}/hide`, decision],
    ["POST", `/v1/admin/events/${id}/unhide`, '{"reason":"ok"}'],
    ["POST", `/v1/admin/events/${id}/cancel`, decision],
    ["POST", `/v1/admin/users/${id}/suspend`, decision],
    ["POST", `/v1/admin/users/${id}/reactivate`, '{"reason":"appeal"}'],
    ["POST", `/v1/admin/photos/${id}/approve`, "{}"],
    ["POST", `/v1/admin/photos/${id}/reject`, decision],
    ["PATCH", `/v1/admin/events/${id}/attendance`, `{"user_id":"${rid}","attendance":"attended","reason":"dispute"}`],
  ];
  for (const [method, path, body] of routes) {
    assert.equal((await send(backend, request(method, path, { token: "mfa", body }))).status, 200, `${method} ${path}`);
  }
  assert.deepEqual(calls.map((c) => [c.fn, c.args]), [
    ["api_admin_reports", { p_state: "closed" }],
    ["api_admin_users", { p_q: "ann" }],
    ["api_admin_photos", { p_state: "pending" }],
    ["api_admin_metrics", { p_days: 7 }],
    ["api_admin_actions", { p_target_id: id }],
    ["api_admin_report", { p_report_id: rid }],
    ["api_admin_report_update", { p_report_id: rid, p_action: "close", p_note: "done" }],
    ["api_admin_user", { p_user_id: id }],
    ["api_admin_event", { p_event_id: id }],
    ["api_admin_message_remove", { p_message_id: id, p_report_id: rid, p_reason: "spam" }],
    ["api_admin_event_visibility", { p_event_id: id, p_hidden: true, p_report_id: rid, p_reason: "spam" }],
    ["api_admin_event_visibility", { p_event_id: id, p_hidden: false, p_report_id: null, p_reason: "ok" }],
    ["api_admin_event_cancel", { p_event_id: id, p_report_id: rid, p_reason: "spam" }],
    ["api_admin_user_suspend", { p_user_id: id, p_report_id: rid, p_reason: "spam" }],
    ["api_admin_user_reactivate", { p_user_id: id, p_report_id: null, p_reason: "appeal" }],
    ["api_admin_photo_review", { p_photo_id: id, p_decision: "approve", p_report_id: null, p_reason: null }],
    ["api_admin_photo_review", { p_photo_id: id, p_decision: "reject", p_report_id: rid, p_reason: "spam" }],
    ["api_admin_attendance", { p_event_id: id, p_user_id: rid, p_attendance: "attended", p_report_id: null, p_reason: "dispute" }],
  ]);
});

test("moderator routes reject bad ids and unknown commands before the database", async () => {
  const { backend, calls } = fakeBackend();
  const id = "33333333-3333-4333-8333-333333333333";
  const bad: [string, string, string?, number?][] = [
    ["POST", `/v1/admin/users/${id}/suspend`, '{"reason":"x","report_id":"nope"}', 400],
    ["PATCH", `/v1/admin/events/${id}/attendance`, '{"user_id":"nope","attendance":"attended","reason":"x"}', 400],
    ["GET", "/v1/admin/actions?target_id=nope", undefined, 400],
    ["GET", "/v1/admin/metrics?days=-1", undefined, 400],
    ["POST", `/v1/admin/users/${id}/delete`, '{"reason":"x"}', 404],
    ["GET", "/v1/admin/users/nope", undefined, 404],
    ["DELETE", `/v1/admin/events/${id}`, undefined, 404],
  ];
  for (const [method, path, body, status] of bad) {
    assert.equal((await send(backend, request(method, path, { token: "mfa", body }))).status, status, `${method} ${path}`);
  }
  assert.equal(calls.length, 0);
});

test("moderator photos get a five-minute signed URL", async () => {
  const id = "33333333-3333-4333-8333-333333333333";
  const { backend } = fakeBackend({ api_admin_photo_access: { data: { id }, storage: { key: "u2/a.jpg" } } });
  const { status, body } = await send(backend, request("GET", `/v1/admin/photos/${id}`, { token: "mfa" }));
  assert.equal(status, 200);
  assert.equal(body.data.url, "https://signed/u2/a.jpg?ttl=300");
  assert.ok(!JSON.stringify(body).includes("storage"));
});

test("the moderator site's origin gets CORS headers; other origins and routes do not", async () => {
  const { backend } = fakeBackend();
  const site = { Origin: "http://localhost:5180" };
  const preflight = await handle(request("OPTIONS", "/v1/admin/reports", { headers: site }), backend, () => NOW);
  assert.equal(preflight.status, 204);
  assert.equal(preflight.headers.get("Access-Control-Allow-Origin"), "http://localhost:5180");
  assert.match(preflight.headers.get("Access-Control-Allow-Headers") ?? "", /Authorization/);
  const denied = await handle(request("GET", "/v1/admin/me", { headers: site }), backend, () => NOW);
  assert.equal(denied.status, 401);
  assert.equal(denied.headers.get("Access-Control-Allow-Origin"), "http://localhost:5180");
  const other = await handle(request("GET", "/v1/admin/me", { token: "mfa", headers: { Origin: "https://evil.example" } }), backend, () => NOW);
  assert.equal(other.headers.get("Access-Control-Allow-Origin"), null);
  const app = await handle(request("GET", "/v1/me", { token: "good", headers: site }), backend, () => NOW);
  assert.equal(app.headers.get("Access-Control-Allow-Origin"), null);
});

test("text refused by the database filter becomes 400 TEXT_NOT_ALLOWED on its field", async () => {
  assert.equal(textRejection({ code: "23505", details: "x" }), null);
  const refused = textRejection({ code: "SH400", details: "about" })!;
  assert.deepEqual(refused.error?.field_errors, { about: "inappropriate" });
  assert.equal(textRejection({ code: "SH400", details: "Robert'); drop" })!.error?.field_errors?.text, "inappropriate");
  const { backend } = fakeBackend({ api_event_message_send: refused });
  const id = "33333333-3333-4333-8333-333333333333";
  const { status, body } = await send(backend, request("POST", `/v1/events/${id}/messages`,
    { token: "good", body: `{"text":"x","client_message_id":"${id}"}` }));
  assert.equal(status, 400);
  assert.equal(body.error.code, "TEXT_NOT_ALLOWED");
  assert.deepEqual(body.error.field_errors, { about: "inappropriate" });
});

test("chat texts reach the database encrypted and come back readable", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const key = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
  const { backend, calls } = fakeBackend();
  let stored = "";
  backend.rpc = async (fn, args, token) => {
    calls.push({ fn, args, token });
    if (fn === "api_event_message_send") stored = String(args.p_body);
    return { data: [{ id: key, body: stored, kind: "user" }, { kind: "system", body: "event_cancelled" }] };
  };
  const sent = await send(backend, request("POST", `/v1/events/${id}/messages`,
    { token: "good", body: `{"text":"Встретимся в 7","client_message_id":"${key}"}` }));
  assert.ok(stored.startsWith(CIPHER_PREFIX) && !stored.includes("Встретимся"));
  assert.equal(sent.body.data[0].body, "Встретимся в 7");
  assert.equal(sent.body.data[1].body, "event_cancelled");
  const page = await send(backend, request("GET", `/v1/events/${id}/messages`, { token: "good" }));
  assert.equal(page.body.data[0].body, "Встретимся в 7");

  const keyless = fakeBackend().backend;
  delete keyless.messageKey;
  const refused = await send(keyless, request("POST", `/v1/events/${id}/messages`,
    { token: "good", body: `{"text":"Hi","client_message_id":"${key}"}` }));
  assert.equal(refused.status, 503, "without the key nothing is stored in the clear");
});

test("profile games pass when and cursor through, with the page's next_cursor", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const { backend, calls } = fakeBackend({ api_profile_games: { data: [{ id: "e1" }], next_cursor: "abc" } as RpcResult });
  assert.equal((await send(backend, request("GET", `/v1/profiles/${id}/games?when=past`))).status, 401);
  const page = await send(backend, request("GET", `/v1/profiles/${id}/games?when=past&cursor=abc`, { token: "good" }));
  assert.deepEqual(page.body, { data: [{ id: "e1" }], next_cursor: "abc" });
  assert.deepEqual(calls.map((c) => [c.fn, c.args]), [
    ["api_profile_games", { p_profile_id: id, p_when: "past", p_cursor: "abc" }],
  ]);
});

test("score routes need a session and pass sets and sides to the database", async () => {
  const id = "11111111-2222-4333-8444-555555555555";
  const a = "66666666-7777-4888-9999-000000000000";
  const { backend, calls } = fakeBackend();
  const body = `{"sets":[[6,3],[4,6]],"side_a":["${a}"],"side_b":["${id}"]}`;
  for (const [method, b] of [["PUT", body], ["DELETE", undefined]] as const) {
    assert.equal((await send(backend, request(method, `/v1/events/${id}/score`, { body: b }))).status, 401);
    assert.equal((await send(backend, request(method, `/v1/events/${id}/score`, { token: "good", body: b }))).status, 200);
  }
  assert.deepEqual(calls.map((c) => [c.fn, c.args]), [
    ["api_event_score_set", { p_event_id: id, p_sets: [[6, 3], [4, 6]], p_side_a: [a], p_side_b: [id] }],
    ["api_event_score_delete", { p_event_id: id }],
  ]);
});
