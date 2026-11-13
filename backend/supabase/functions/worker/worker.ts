// Outbox worker logic, separate from Deno so it can be tested with `node --test`.

export type OutboxRow = { id: string; dedupe_key: string; kind: string; payload: Record<string, unknown>; attempts: number };

export type OutboxStore = {
  claim(limit: number): Promise<OutboxRow[]>;
  complete(id: string, attempt: number): Promise<void>;
  fail(id: string, attempt: number, error: string): Promise<void>;
  /** Time-based state changes that queue their own outbox rows (requests expire at the start, events complete at the end). */
  housekeeping?(): Promise<void>;
};

export type Handler = (row: OutboxRow) => Promise<void>;

// `ping` only proves the pipeline; index.ts adds `push` and `reminder` (push.ts).
export const handlers: Record<string, Handler> = {
  ping: async () => {},
};

const BATCH_SIZE = 20;
const MAX_BATCHES = 5;

export type RunResult = { claimed: number; sent: number; failed: number };

// Rows are processed one at a time; a failing row never stops the others. Errors are stored, so
// handlers must not put message bodies or secrets in them.
export async function runOnce(store: OutboxStore, registry: Record<string, Handler> = handlers): Promise<RunResult> {
  const result: RunResult = { claimed: 0, sent: 0, failed: 0 };
  await store.housekeeping?.();
  for (let batch = 0; batch < MAX_BATCHES; batch++) {
    const rows = await store.claim(BATCH_SIZE);
    if (rows.length === 0) break;
    result.claimed += rows.length;
    for (const row of rows) {
      try {
        const handler = registry[row.kind];
        if (!handler) throw new Error(`no handler for kind ${row.kind}`);
        await handler(row);
        await store.complete(row.id, row.attempts);
        result.sent++;
      } catch (error) {
        await store.fail(row.id, row.attempts, error instanceof Error ? error.message : "unknown error");
        result.failed++;
      }
    }
    if (rows.length < BATCH_SIZE) break;
  }
  return result;
}

function sameSecret(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let difference = 0;
  for (let i = 0; i < a.length; i++) difference |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return difference === 0;
}

// Not a client API: only the scheduler knows the secret. No secret configured means closed.
export async function handleWorkerRequest(request: Request, secret: string | undefined, store: OutboxStore,
  registry: Record<string, Handler> = handlers): Promise<Response> {
  const json = (status: number, body: unknown) =>
    new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
  if (!secret) return json(503, { error: { code: "TEMPORARILY_UNAVAILABLE", message: "Try again later" } });
  if (!sameSecret(request.headers.get("x-worker-secret") ?? "", secret)) {
    return json(404, { error: { code: "NOT_FOUND", message: "Not found" } });
  }
  if (request.method !== "POST") return json(404, { error: { code: "NOT_FOUND", message: "Not found" } });
  try {
    return json(200, { data: await runOnce(store, registry) });
  } catch {
    return json(503, { error: { code: "TEMPORARILY_UNAVAILABLE", message: "Try again later" } });
  }
}
