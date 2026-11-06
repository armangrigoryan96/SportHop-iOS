// Run: node --test backend/supabase/functions/api/  (Node 23+ runs TypeScript directly)
import { test } from "node:test";
import assert from "node:assert/strict";
import { type Backend, handle, lastAuthenticatedAt, MAX_BODY_BYTES, type RpcResult } from "./router.ts";

const NOW = new Date("2026-11-05T12:00:00Z");
const nowSeconds = NOW.getTime() / 1000;

function fakeBackend(results: Record<string, RpcResult> = {}, authAt = nowSeconds) {
  const calls: { fn: string; args: Record<string, unknown>; token: string | null }[] = [];
  const backend: Backend = {
    async verifyToken(token) {
      return token === "good" ? { userId: "u1", claims: { amr: [{ method: "otp", timestamp: authAt }] } } : null;
    },
    async rpc(fn, args, token) {
      calls.push({ fn, args, token });
      return results[fn] ?? { data: { fn } };
    },
  };
  return { backend, calls };
}

function request(method: string, path: string, init: { token?: string; body?: string } = {}) {
  const headers: Record<string, string> = {};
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
