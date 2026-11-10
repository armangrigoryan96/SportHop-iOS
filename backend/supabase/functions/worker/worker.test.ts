// Run: node --test backend/supabase/functions/worker/  (Node 23+ runs TypeScript directly)
import { test } from "node:test";
import assert from "node:assert/strict";
import { handleWorkerRequest, type Handler, type OutboxRow, type OutboxStore, runOnce } from "./worker.ts";

function row(id: string, kind = "ping"): OutboxRow {
  return { id, dedupe_key: `key-${id}`, kind, payload: {}, attempts: 1 };
}

function fakeStore(batches: OutboxRow[][]) {
  const completed: string[] = [];
  const failed: { id: string; error: string }[] = [];
  let claims = 0;
  const store: OutboxStore = {
    async claim() {
      return batches[claims++] ?? [];
    },
    async complete(id) {
      completed.push(id);
    },
    async fail(id, _attempt, error) {
      failed.push({ id, error });
    },
  };
  return { store, completed, failed, claimCount: () => claims };
}

function workerRequest(secret?: string, method = "POST") {
  return new Request("https://x.supabase.co/functions/v1/worker", {
    method,
    headers: secret ? { "x-worker-secret": secret } : {},
  });
}

test("a failing row is recorded and the others still run", async () => {
  const { store, completed, failed } = fakeStore([[row("a"), row("b", "boom"), row("c")]]);
  const registry: Record<string, Handler> = {
    ping: async () => {},
    boom: async () => {
      throw new Error("provider down");
    },
  };
  assert.deepEqual(await runOnce(store, registry), { claimed: 3, sent: 2, failed: 1 });
  assert.deepEqual(completed, ["a", "c"]);
  assert.deepEqual(failed, [{ id: "b", error: "provider down" }]);
});

test("an unknown kind fails instead of being marked sent", async () => {
  const { store, completed, failed } = fakeStore([[row("a", "mystery")]]);
  assert.deepEqual(await runOnce(store), { claimed: 1, sent: 0, failed: 1 });
  assert.deepEqual(completed, []);
  assert.equal(failed[0].error, "no handler for kind mystery");
});

test("a short batch ends the run", async () => {
  const { store, claimCount } = fakeStore([[row("a")], [row("b")]]);
  assert.equal((await runOnce(store)).claimed, 1);
  assert.equal(claimCount(), 1);
});

test("a run is limited to five full batches", async () => {
  const full = Array.from({ length: 20 }, (_, i) => row(String(i)));
  const { store, claimCount } = fakeStore(Array.from({ length: 9 }, () => full));
  assert.equal((await runOnce(store)).claimed, 100);
  assert.equal(claimCount(), 5);
});

test("wrong or missing secret gets 404 and touches nothing", async () => {
  const { store, claimCount } = fakeStore([[row("a")]]);
  assert.equal((await handleWorkerRequest(workerRequest("wrong"), "right", store)).status, 404);
  assert.equal((await handleWorkerRequest(workerRequest(), "right", store)).status, 404);
  assert.equal(claimCount(), 0);
});

test("no configured secret stays closed", async () => {
  const { store, claimCount } = fakeStore([[row("a")]]);
  assert.equal((await handleWorkerRequest(workerRequest(""), undefined, store)).status, 503);
  assert.equal(claimCount(), 0);
});

test("only POST runs the worker", async () => {
  const { store, claimCount } = fakeStore([[row("a")]]);
  assert.equal((await handleWorkerRequest(workerRequest("right", "GET"), "right", store)).status, 404);
  assert.equal(claimCount(), 0);
});

test("the right secret runs and reports counts without payloads", async () => {
  const { store } = fakeStore([[{ ...row("a"), payload: { secret: "do-not-return" } }]]);
  const response = await handleWorkerRequest(workerRequest("right"), "right", store);
  assert.equal(response.status, 200);
  const body = await response.text();
  assert.deepEqual(JSON.parse(body), { data: { claimed: 1, sent: 1, failed: 0 } });
  assert.ok(!body.includes("do-not-return"));
});

test("a database failure answers 503 without details", async () => {
  const store: OutboxStore = {
    claim: async () => {
      throw new Error("connection string with password");
    },
    complete: async () => {},
    fail: async () => {},
  };
  const response = await handleWorkerRequest(workerRequest("right"), "right", store);
  assert.equal(response.status, 503);
  assert.ok(!(await response.text()).includes("password"));
});

test("housekeeping runs before the outbox is claimed", async () => {
  const order: string[] = [];
  const store: OutboxStore = {
    async claim() { order.push("claim"); return []; },
    async complete() {},
    async fail() {},
    async housekeeping() { order.push("housekeeping"); },
  };
  await runOnce(store);
  assert.deepEqual(order, ["housekeeping", "claim"]);
});
