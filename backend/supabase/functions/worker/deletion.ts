// `account_deletion` outbox handler: photos, then personal rows, then the auth user (identities and
// sessions). Each step is safe to repeat, so a failed run is simply retried by the outbox.
import type { Handler } from "./worker.ts";

export type PreparedDeletion = { done: true } | { done: false; user_id: string; storage_keys: string[] };

export type DeletionStore = {
  prepare(jobId: string): Promise<PreparedDeletion>;
  removeFiles(keys: string[]): Promise<void>;
  purge(jobId: string): Promise<void>;
  /** Deletes the auth user; a user that is already gone counts as success. */
  deleteAuthUser(userId: string): Promise<void>;
  finish(jobId: string, error: string | null): Promise<void>;
};

export function deletionHandler(store: DeletionStore): Handler {
  return async (row) => {
    const jobId = typeof row.payload.job_id === "string" ? row.payload.job_id : null;
    if (!jobId) throw new Error("account_deletion without job_id");
    const job = await store.prepare(jobId);
    if (job.done) return;
    try {
      if (job.storage_keys.length) await store.removeFiles(job.storage_keys);
      await store.purge(jobId);
      await store.deleteAuthUser(job.user_id);
      await store.finish(jobId, null);
    } catch (error) {
      // Kept on the job for operators; never contains personal data, only the failing step.
      const message = error instanceof Error ? error.message : "unknown error";
      await store.finish(jobId, message);
      throw error;
    }
  };
}
