// `worker` Edge Function, called on a schedule (see backend/RUNBOOK.md). Deployed with
// verify_jwt = false because the scheduler authenticates with x-worker-secret instead.
import { createClient } from "npm:@supabase/supabase-js@2.49.1";
import { deletionHandler } from "./deletion.ts";
import { apnsSender, type PreparedPush, pushHandler, type PushSender, type PushStore } from "./push.ts";
import { handlers, handleWorkerRequest, type OutboxRow, type OutboxStore } from "./worker.ts";

const database = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});

async function call<T>(fn: string, args: Record<string, unknown>): Promise<T> {
  const { data, error } = await database.rpc(fn, args);
  if (error) throw new Error(`${fn}: ${error.code ?? ""} ${error.message}`);
  return data as T;
}

const store: OutboxStore = {
  claim: (limit) => call<OutboxRow[]>("outbox_claim", { p_limit: limit }),
  complete: async (id, attempt) => {
    await call("outbox_complete", { p_id: id, p_attempt: attempt });
  },
  fail: async (id, attempt, error) => {
    await call("outbox_fail", { p_id: id, p_attempt: attempt, p_error: error });
  },
  housekeeping: async () => {
    await call("expire_started_requests", {});
    await call("complete_ended_events", {});
    await call("purge_expired_chats", {});
  },
};

const pushStore: PushStore = {
  prepare: (outboxId) => call<PreparedPush>("push_prepare", { p_outbox_id: outboxId }),
  unregistered: async (installationId, token) => {
    await call("device_token_unregistered", { p_installation_id: installationId, p_token: token });
  },
};

// APNs is optional: without its secrets pushes are skipped and the inbox still works. Android (FCM)
// has no sender yet, so Android tokens are skipped the same way.
const senders: PushSender[] = [];
const apnsKey = Deno.env.get("APNS_PRIVATE_KEY");
if (apnsKey) {
  senders.push(apnsSender({
    keyId: Deno.env.get("APNS_KEY_ID")!, teamId: Deno.env.get("APNS_TEAM_ID")!, privateKey: apnsKey,
    bundleId: Deno.env.get("APNS_BUNDLE_ID")!, sandbox: Deno.env.get("APNS_ENVIRONMENT") !== "production",
  }));
}
const push = pushHandler(pushStore, senders);

const deletion = deletionHandler({
  prepare: (jobId) => call("account_deletion_prepare", { p_job_id: jobId }),
  removeFiles: async (keys) => {
    // Each photo's avatar thumbnail (api/router.ts thumbnailKey) goes with it.
    const all = keys.flatMap((key) => [key, key.replace(/\.jpg$/, "") + ".thumb.jpg"]);
    const { error } = await database.storage.from("profile-photos").remove(all);
    if (error) throw new Error(`storage: ${error.message}`);
  },
  purge: async (jobId) => {
    await call("account_deletion_purge", { p_job_id: jobId });
  },
  deleteAuthUser: async (userId) => {
    const { error } = await database.auth.admin.deleteUser(userId);
    if (error && error.status !== 404) throw new Error(`auth: ${error.status ?? ""} ${error.message}`);
  },
  finish: async (jobId, error) => {
    await call("account_deletion_finish", { p_job_id: jobId, p_error: error });
  },
});

const registry = { ...handlers, push, reminder: push, account_deletion: deletion };

Deno.serve((request) => handleWorkerRequest(request, Deno.env.get("WORKER_SECRET"), store, registry));
