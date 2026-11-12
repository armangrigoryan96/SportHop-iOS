// Run: node --test backend/supabase/functions/worker/  (Node 23+ runs TypeScript directly)
import { test } from "node:test";
import assert from "node:assert/strict";
import { deletionHandler, type DeletionStore, type PreparedDeletion } from "./deletion.ts";
import type { OutboxRow } from "./worker.ts";

const row: OutboxRow = { id: "o1", dedupe_key: "k", kind: "account_deletion", payload: { job_id: "job-1" }, attempts: 1 };

function fakeStore(prepared: PreparedDeletion, failAt?: string) {
  const steps: string[] = [];
  const step = async (name: string) => {
    steps.push(name);
    if (name === failAt) throw new Error(`${name} failed`);
  };
  const store: DeletionStore = {
    prepare: async (id) => { steps.push(`prepare ${id}`); return prepared; },
    removeFiles: (keys) => step(`files ${keys.join(",")}`),
    purge: () => step("purge"),
    deleteAuthUser: (id) => step(`auth ${id}`),
    finish: async (_id, error) => { steps.push(`finish ${error ?? "ok"}`); },
  };
  return { store, steps };
}

test("files go first, then rows, then the auth user", async () => {
  const { store, steps } = fakeStore({ done: false, user_id: "u1", storage_keys: ["u1/a.jpg", "u1/b.jpg"] });
  await deletionHandler(store)(row);
  assert.deepEqual(steps, ["prepare job-1", "files u1/a.jpg,u1/b.jpg", "purge", "auth u1", "finish ok"]);
});

test("a finished job does nothing; no files skips storage", async () => {
  const done = fakeStore({ done: true });
  await deletionHandler(done.store)(row);
  assert.deepEqual(done.steps, ["prepare job-1"]);
  const empty = fakeStore({ done: false, user_id: "u1", storage_keys: [] });
  await deletionHandler(empty.store)(row);
  assert.deepEqual(empty.steps, ["prepare job-1", "purge", "auth u1", "finish ok"]);
});

test("a failing step is recorded on the job and retried by the outbox", async () => {
  const { store, steps } = fakeStore({ done: false, user_id: "u1", storage_keys: [] }, "auth u1");
  await assert.rejects(deletionHandler(store)(row), /auth u1 failed/);
  assert.deepEqual(steps, ["prepare job-1", "purge", "auth u1", "finish auth u1 failed"]);
});
