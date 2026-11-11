// `worker` Edge Function, called on a schedule (see backend/RUNBOOK.md). Deployed with
// verify_jwt = false because the scheduler authenticates with x-worker-secret instead.
import { createClient } from "npm:@supabase/supabase-js@2.49.1";
import { handleWorkerRequest, type OutboxRow, type OutboxStore } from "./worker.ts";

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

Deno.serve((request) => handleWorkerRequest(request, Deno.env.get("WORKER_SECRET"), store));
