// Routing and envelopes for the `api` Edge Function. No Deno or Supabase imports here, so the
// logic runs under `node --test` too; index.ts wires in the real Supabase client.
//
// Business rules live in PostgreSQL functions (migrations/*_api_functions.sql). This layer only
// checks the session, parses the request, calls the function and maps its result to HTTP.

export type RpcResult = { data?: unknown; error?: RpcError };
export type RpcError = { status: number; code: string; message: string; field_errors?: Record<string, string> };

export interface Backend {
  /** Verifies the access token with Supabase Auth. Returns null if invalid, expired or revoked. */
  verifyToken(token: string): Promise<{ userId: string; claims: Record<string, unknown> } | null>;
  /** Calls a database function as the given user (or as a guest when token is null). */
  rpc(fn: string, args: Record<string, unknown>, token: string | null): Promise<RpcResult>;
}

export const MAX_BODY_BYTES = 16 * 1024;
/** Linking another sign-in method needs a sign-in no older than this. */
export const RECENT_AUTH_SECONDS = 10 * 60;

type Context = { request: Request; requestId: string; backend: Backend; now: () => Date };
type Session = { token: string; userId: string; claims: Record<string, unknown> };

export async function handle(request: Request, backend: Backend, now: () => Date = () => new Date()): Promise<Response> {
  const requestId = crypto.randomUUID();
  const ctx: Context = { request, requestId, backend, now };
  try {
    return await route(ctx);
  } catch {
    return errorResponse(ctx, { status: 503, code: "TEMPORARILY_UNAVAILABLE", message: "Try again later" });
  }
}

async function route(ctx: Context): Promise<Response> {
  const { request } = ctx;
  // Deployed as /functions/v1/api/v1/...; the function sees /api/v1/...
  const path = new URL(request.url).pathname.replace(/^\/(functions\/v1\/)?api(?=\/)/, "").replace(/\/+$/, "");
  const method = request.method.toUpperCase();

  if (path === "/v1/config" && method === "GET") {
    return fromRpc(ctx, await ctx.backend.rpc("api_config", {}, null));
  }

  if (path === "/v1/analytics/events" && method === "POST") {
    // Guests allowed; a token, if sent, must be valid so the account ID is never guessed.
    const session = await optionalSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_record_analytics", { events: body.events ?? null }, session?.token ?? null));
  }

  if (path === "/v1/me" && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_me", {}, session.token));
  }

  if (path === "/v1/me/onboarding" && method === "PATCH") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_me_update_onboarding", { payload: body }, session.token));
  }

  const device = path.match(/^\/v1\/me\/devices\/([0-9A-Za-z-]{8,64})$/);
  if (device && method === "DELETE") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_me_unregister_device", { p_installation_id: device[1] }, session.token));
  }

  // Provider linking is done with Supabase Auth's manual linking, from a recently
  // authenticated session only. The app asks here first; see backend/README.md.
  if (path === "/v1/me/identities/link-check" && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const authenticatedAt = lastAuthenticatedAt(session.claims);
    const age = authenticatedAt === null ? Infinity : ctx.now().getTime() / 1000 - authenticatedAt;
    if (age > RECENT_AUTH_SECONDS) {
      return errorResponse(ctx, { status: 403, code: "REAUTHENTICATION_REQUIRED", message: "Sign in again to link another method" });
    }
    return json(ctx, 200, {
      data: { allowed: true, valid_until: new Date((authenticatedAt! + RECENT_AUTH_SECONDS) * 1000).toISOString() },
    });
  }

  return errorResponse(ctx, { status: 404, code: "NOT_FOUND", message: "Not found" });
}

/** Latest authentication time (seconds) from the Supabase JWT `amr` claim. */
export function lastAuthenticatedAt(claims: Record<string, unknown>): number | null {
  const amr = claims.amr;
  if (!Array.isArray(amr)) return null;
  const times = amr
    .map((entry) => (entry && typeof entry === "object" ? (entry as { timestamp?: unknown }).timestamp : undefined))
    .filter((t): t is number => typeof t === "number" && Number.isFinite(t));
  return times.length ? Math.max(...times) : null;
}

function bearerToken(request: Request): string | null | undefined {
  const header = request.headers.get("Authorization");
  if (header === null) return null;
  const match = header.match(/^Bearer\s+(\S+)$/i);
  return match ? match[1] : undefined;
}

async function optionalSession(ctx: Context): Promise<Session | null | Response> {
  const token = bearerToken(ctx.request);
  if (token === null) return null;
  return requireSession(ctx);
}

async function requireSession(ctx: Context): Promise<Session | Response> {
  const token = bearerToken(ctx.request);
  const user = token ? await ctx.backend.verifyToken(token) : null;
  if (!token || !user) {
    return errorResponse(ctx, { status: 401, code: "UNAUTHENTICATED", message: "Session missing or expired" });
  }
  return { token, userId: user.userId, claims: user.claims };
}

async function readJsonObject(ctx: Context): Promise<Record<string, unknown> | Response> {
  const text = await ctx.request.text();
  if (new TextEncoder().encode(text).length > MAX_BODY_BYTES) {
    return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Request body too large" });
  }
  try {
    const value: unknown = JSON.parse(text);
    if (value && typeof value === "object" && !Array.isArray(value)) return value as Record<string, unknown>;
  } catch {
    // fall through
  }
  return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Body must be a JSON object" });
}

function fromRpc(ctx: Context, result: RpcResult): Response {
  if (result.error) return errorResponse(ctx, result.error);
  return json(ctx, 200, { data: result.data });
}

function errorResponse(ctx: Context, error: RpcError): Response {
  const body: Record<string, unknown> = { code: error.code, message: error.message };
  if (error.field_errors) body.field_errors = error.field_errors;
  return json(ctx, error.status, { error: body, request_id: ctx.requestId });
}

function json(ctx: Context, status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", "X-Request-Id": ctx.requestId },
  });
}
