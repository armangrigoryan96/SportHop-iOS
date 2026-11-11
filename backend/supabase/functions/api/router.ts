// Routing and envelopes for the `api` Edge Function. No Deno or Supabase imports here, so the
// logic runs under `node --test` too; index.ts wires in the real Supabase client.
//
// Business rules live in PostgreSQL functions (migrations/*_api_functions.sql). This layer only
// checks the session, parses the request, calls the function and maps its result to HTTP.

import { cleanJpeg } from "./jpeg.ts";

/** `storage` tells this layer which files to touch; it never reaches the client. */
export type RpcResult = { data?: unknown; error?: RpcError; storage?: StorageHint };
export type StorageHint = { upload_key?: string; key?: string; remove_keys?: string[] };
export type RpcError = { status: number; code: string; message: string; field_errors?: Record<string, string> };

export interface Backend {
  /** Verifies the access token with Supabase Auth. Returns null if invalid, expired or revoked. */
  verifyToken(token: string): Promise<{ userId: string; claims: Record<string, unknown> } | null>;
  /** Calls a database function as the given user (or as a guest when token is null). */
  rpc(fn: string, args: Record<string, unknown>, token: string | null): Promise<RpcResult>;
  /** Calls a database function with the service role (for steps clients must not call directly). */
  serviceRpc(fn: string, args: Record<string, unknown>): Promise<RpcResult>;
  /** Private `profile-photos` bucket, accessed with the service role. */
  photos: PhotoStorage;
}

export interface PhotoStorage {
  /** One-time URL the app PUTs the JPEG to. */
  uploadUrl(key: string): Promise<string>;
  download(key: string): Promise<Uint8Array | null>;
  /** Overwrites the file at key. */
  upload(key: string, bytes: Uint8Array): Promise<void>;
  remove(keys: string[]): Promise<void>;
  signedUrl(key: string, seconds: number): Promise<string>;
}

/** Photo view URLs expire within five minutes (SC-03). */
export const PHOTO_URL_SECONDS = 300;
const UUID = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";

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

  if (path === "/v1/me/profile" && method === "PATCH") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_me_update_profile", { payload: body }, session.token));
  }

  const profile = path.match(new RegExp(`^/v1/profiles/(${UUID})$`, "i"));
  if (profile && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_profile", { p_profile_id: profile[1] }, session.token));
  }

  // Guests may browse; a token, if sent, must be valid (members also get avatars and rosters).
  if (path === "/v1/events" && method === "GET") {
    const session = await optionalSession(ctx);
    if (session instanceof Response) return session;
    const query = parseEventQuery(new URL(request.url).searchParams);
    if ("field_errors" in query) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid filters", field_errors: query.field_errors });
    }
    const result = await ctx.backend.rpc("api_events_search", { p: query.p }, session?.token ?? null);
    if (result.error) return errorResponse(ctx, result.error);
    return json(ctx, 200, result);
  }

  const event = path.match(new RegExp(`^/v1/events/(${UUID})$`, "i"));
  if (event && method === "GET") {
    const session = await optionalSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_detail", { p_event_id: event[1] }, session?.token ?? null));
  }

  // Event authoring (SC-05). A retried create with the same Idempotency-Key returns the same draft;
  // publish and cancel are safe to retry by themselves.
  if (path === "/v1/events" && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const key = request.headers.get("Idempotency-Key")?.trim() ?? "";
    if (!new RegExp(`^${UUID}$`, "i").test(key)) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Idempotency-Key header must be a UUID" });
    }
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_create", { payload: body, p_idempotency_key: key }, session.token));
  }

  if (event && method === "PATCH") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_update", { p_event_id: event[1], payload: body }, session.token));
  }

  if (event && method === "DELETE") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_delete", { p_event_id: event[1] }, session.token));
  }

  const eventCommand = path.match(new RegExp(`^/v1/events/(${UUID})/(edit|publish|cancel)$`, "i"));
  if (eventCommand && method === (eventCommand[2] === "edit" ? "GET" : "POST")) {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const id = eventCommand[1];
    if (eventCommand[2] === "edit") {
      return fromRpc(ctx, await ctx.backend.rpc("api_event_edit", { p_event_id: id }, session.token));
    }
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    if (eventCommand[2] === "publish") {
      const version = body.expected_version;
      if (version !== undefined && version !== null && !Number.isInteger(version)) {
        return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid expected_version", field_errors: { expected_version: "invalid" } });
      }
      return fromRpc(ctx, await ctx.backend.rpc("api_event_publish", { p_event_id: id, p_expected_version: version ?? null }, session.token));
    }
    const reason = typeof body.reason === "string" ? body.reason : null;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_cancel", { p_event_id: id, p_reason: reason }, session.token));
  }

  // Joining (SC-06). Each command is safe to retry: memberships and payment records are one row
  // per event and member, and repeating a decision returns the current state.
  const requests = path.match(new RegExp(`^/v1/events/(${UUID})/requests$`, "i"));
  if (requests && (method === "GET" || method === "POST")) {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    if (method === "GET") {
      return fromRpc(ctx, await ctx.backend.rpc("api_event_requests", { p_event_id: requests[1] }, session.token));
    }
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    const note = typeof body.note === "string" ? body.note : null;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_request", { p_event_id: requests[1], p_note: note }, session.token));
  }

  const decision = path.match(new RegExp(`^/v1/events/(${UUID})/members/(${UUID})/decision$`, "i"));
  if (decision && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_decision", {
      p_event_id: decision[1], p_user_id: decision[2],
      p_decision: typeof body.decision === "string" ? body.decision : null,
      p_reason: typeof body.reason === "string" ? body.reason : null,
    }, session.token));
  }

  const leave = path.match(new RegExp(`^/v1/events/(${UUID})/leave$`, "i"));
  if (leave && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_leave", { p_event_id: leave[1] }, session.token));
  }

  const payments = path.match(new RegExp(`^/v1/events/(${UUID})/payments$`, "i"));
  if (payments && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_payments", { p_event_id: payments[1] }, session.token));
  }

  const payment = path.match(new RegExp(`^/v1/events/(${UUID})/payments/(${UUID})$`, "i"));
  if (payment && method === "PATCH") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_payment_update", {
      p_event_id: payment[1], p_user_id: payment[2], p_status: typeof body.status === "string" ? body.status : null,
    }, session.token));
  }

  // After the event (SC-07): host-entered attendance and the private "play again?" answer.
  const attendance = path.match(new RegExp(`^/v1/events/(${UUID})/attendance$`, "i"));
  if (attendance && method === "PATCH") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    const userId = typeof body.user_id === "string" && new RegExp(`^${UUID}$`, "i").test(body.user_id) ? body.user_id : null;
    if (!userId) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid user_id", field_errors: { user_id: "invalid" } });
    }
    return fromRpc(ctx, await ctx.backend.rpc("api_event_attendance", {
      p_event_id: attendance[1], p_user_id: userId,
      p_attendance: typeof body.attendance === "string" ? body.attendance : null,
    }, session.token));
  }

  const feedback = path.match(new RegExp(`^/v1/events/(${UUID})/feedback$`, "i"));
  if (feedback && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_feedback", {
      p_event_id: feedback[1], p_answer: typeof body.answer === "string" ? body.answer : null,
    }, session.token));
  }

  // A retried duplicate with the same Idempotency-Key returns the same draft.
  const duplicate = path.match(new RegExp(`^/v1/events/(${UUID})/duplicate$`, "i"));
  if (duplicate && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const key = request.headers.get("Idempotency-Key")?.trim() ?? "";
    if (!new RegExp(`^${UUID}$`, "i").test(key)) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Idempotency-Key header must be a UUID" });
    }
    return fromRpc(ctx, await ctx.backend.rpc("api_event_duplicate", { p_event_id: duplicate[1], p_idempotency_key: key }, session.token));
  }

  // Event chat (SC-08). A retried send with the same client_message_id returns the stored message.
  if (path === "/v1/me/chats" && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_me_chats", {}, session.token));
  }

  const messages = path.match(new RegExp(`^/v1/events/(${UUID})/messages$`, "i"));
  if (messages && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const params = new URL(request.url).searchParams;
    const cursors: Record<string, number | null> = {};
    for (const name of ["before", "after"]) {
      const value = params.get(name);
      if (value !== null && !/^\d{1,18}$/.test(value)) {
        return errorResponse(ctx, { status: 400, code: "VALIDATION", message: `Invalid ${name}`, field_errors: { [name]: "invalid" } });
      }
      cursors[name] = value === null ? null : Number(value);
    }
    const result = await ctx.backend.rpc("api_event_messages", {
      p_event_id: messages[1], p_before: cursors.before, p_after: cursors.after,
    }, session.token);
    if (result.error) return errorResponse(ctx, result.error);
    return json(ctx, 200, result);
  }

  if (messages && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    const clientId = typeof body.client_message_id === "string" && new RegExp(`^${UUID}$`, "i").test(body.client_message_id)
      ? body.client_message_id : null;
    if (!clientId) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "client_message_id must be a UUID", field_errors: { client_message_id: "invalid" } });
    }
    return fromRpc(ctx, await ctx.backend.rpc("api_event_message_send", {
      p_event_id: messages[1], p_text: typeof body.text === "string" ? body.text : null, p_client_id: clientId,
    }, session.token));
  }

  const message = path.match(new RegExp(`^/v1/messages/(${UUID})$`, "i"));
  if (message && method === "DELETE") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_message_delete", { p_message_id: message[1] }, session.token));
  }

  const hide = path.match(new RegExp(`^/v1/messages/(${UUID})/hide$`, "i"));
  if (hide && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_message_hide", { p_message_id: hide[1] }, session.token));
  }

  const chatSetting = path.match(new RegExp(`^/v1/events/(${UUID})/chat-(read|mute)$`, "i"));
  if (chatSetting && method === "PATCH") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    if (chatSetting[2] === "read") {
      const sequence = body.last_read_sequence;
      if (!Number.isSafeInteger(sequence) || (sequence as number) < 0) {
        return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid last_read_sequence", field_errors: { last_read_sequence: "invalid" } });
      }
      return fromRpc(ctx, await ctx.backend.rpc("api_chat_read", { p_event_id: chatSetting[1], p_sequence: sequence }, session.token));
    }
    if (typeof body.muted !== "boolean") {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "muted must be true or false", field_errors: { muted: "invalid" } });
    }
    return fromRpc(ctx, await ctx.backend.rpc("api_chat_mute", { p_event_id: chatSetting[1], p_muted: body.muted }, session.token));
  }

  if (path === "/v1/me/events" && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const params = new URL(request.url).searchParams;
    const result = await ctx.backend.rpc("api_me_events", {
      p_section: params.get("section"), p_cursor: params.get("cursor"),
    }, session.token);
    if (result.error) return errorResponse(ctx, result.error);
    return json(ctx, 200, result);
  }

  if (path === "/v1/venues" && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const params = new URL(request.url).searchParams;
    return fromRpc(ctx, await ctx.backend.rpc("api_venues", { p_city_id: params.get("city_id"), p_q: params.get("q") }, session.token));
  }

  if (path === "/v1/me/photos/upload-intent" && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    const result = await ctx.backend.rpc("api_photo_upload_intent", { p_slot: body.slot ?? null }, session.token);
    if (result.error) return errorResponse(ctx, result.error);
    await removeQuietly(ctx, result.storage?.remove_keys);
    const uploadUrl = await ctx.backend.photos.uploadUrl(result.storage!.upload_key!);
    return json(ctx, 200, { data: { ...(result.data as object), upload_url: uploadUrl, content_type: "image/jpeg" } });
  }

  const finalize = path.match(new RegExp(`^/v1/me/photos/(${UUID})/finalize$`, "i"));
  if (finalize && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return finalizePhoto(ctx, session, finalize[1]);
  }

  if (path === "/v1/me/photos/order" && method === "PATCH") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_photos_reorder", { p_photo_ids: body.photo_ids ?? null }, session.token));
  }

  const photo = path.match(new RegExp(`^/v1/me/photos/(${UUID})$`, "i"));
  if (photo && method === "DELETE") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const result = await ctx.backend.rpc("api_photo_delete", { p_photo_id: photo[1] }, session.token);
    if (!result.error) await removeQuietly(ctx, result.storage?.remove_keys);
    return fromRpc(ctx, result);
  }

  const photoView = path.match(new RegExp(`^/v1/photos/(${UUID})$`, "i"));
  if (photoView && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const result = await ctx.backend.rpc("api_photo_access", { p_photo_id: photoView[1] }, session.token);
    if (result.error) return errorResponse(ctx, result.error);
    const url = await ctx.backend.photos.signedUrl(result.storage!.key!, PHOTO_URL_SECONDS);
    const expiresAt = new Date(ctx.now().getTime() + PHOTO_URL_SECONDS * 1000).toISOString();
    return json(ctx, 200, { data: { id: photoView[1], url, expires_at: expiresAt } });
  }

  // Notifications (SC-09). The inbox is the record; pushes are best-effort on top of it.
  if (path === "/v1/me/devices" && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    const text = (name: string) => (typeof body[name] === "string" ? body[name] : null);
    return fromRpc(ctx, await ctx.backend.rpc("api_me_register_device", {
      p_installation_id: text("installation_id"), p_platform: text("platform"), p_token: text("token"),
    }, session.token));
  }

  if (path === "/v1/me/notifications" && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const result = await ctx.backend.rpc("api_me_notifications", {
      p_cursor: new URL(request.url).searchParams.get("cursor"),
    }, session.token);
    if (result.error) return errorResponse(ctx, result.error);
    return json(ctx, 200, result);
  }

  if (path === "/v1/me/notifications/read" && method === "PATCH") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    const ids = body.ids;
    if (ids !== undefined && ids !== null
        && !(Array.isArray(ids) && ids.every((id) => typeof id === "string" && new RegExp(`^${UUID}$`, "i").test(id)))) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "ids must be a list of UUIDs", field_errors: { ids: "invalid" } });
    }
    return fromRpc(ctx, await ctx.backend.rpc("api_me_notifications_read", { p_ids: ids ?? null }, session.token));
  }

  if (path === "/v1/me/notification-settings" && (method === "GET" || method === "PATCH")) {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    if (method === "GET") {
      return fromRpc(ctx, await ctx.backend.rpc("api_me_notification_settings", {}, session.token));
    }
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_me_update_notification_settings", { payload: body }, session.token));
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

// Checks the uploaded file, strips its metadata in place, then commits it to its slot.
async function finalizePhoto(ctx: Context, session: Session, uploadId: string): Promise<Response> {
  const found = await ctx.backend.rpc("api_photo_upload_key", { p_upload_id: uploadId }, session.token);
  if (found.error) return errorResponse(ctx, found.error);
  const key = found.storage!.key!;

  const original = await ctx.backend.photos.download(key);
  if (!original) {
    return errorResponse(ctx, { status: 409, code: "UPLOAD_MISSING", message: "Upload the photo before finishing" });
  }
  const cleaned = cleanJpeg(original);
  if (!cleaned.ok) {
    await ctx.backend.serviceRpc("photo_discard_upload", { p_upload_id: uploadId, p_owner_id: session.userId });
    await removeQuietly(ctx, [key]);
    const message = cleaned.reason === "too_large" ? "Photo is larger than 10 MB"
      : cleaned.reason === "too_many_pixels" ? "Photo is larger than 1600 px"
      : "File is not a valid JPEG photo";
    return errorResponse(ctx, { status: 400, code: "INVALID_IMAGE", message, field_errors: { photo: cleaned.reason } });
  }
  await ctx.backend.photos.upload(key, cleaned.bytes);

  const committed = await ctx.backend.serviceRpc("photo_commit_upload", { p_upload_id: uploadId, p_owner_id: session.userId });
  if (!committed.error) await removeQuietly(ctx, committed.storage?.remove_keys);
  return fromRpc(ctx, committed);
}

// Leftover files are harmless (the bucket is private), so a failed removal never fails a request.
async function removeQuietly(ctx: Context, keys: string[] | undefined) {
  if (!keys?.length) return;
  try {
    await ctx.backend.photos.remove(keys);
  } catch {
    // ignore
  }
}

/**
 * Turns `GET /v1/events` query parameters into typed JSON for `api_events_search`. Only types are
 * checked here; ranges and allowed values are the database function's job.
 *
 * city, from, to (YYYY-MM-DD), sport (comma list), language, beginner, price, available,
 * bbox=min_lat,min_lng,max_lat,max_lng, lat+lng+radius_km, view (list|map), cursor, limit.
 */
export function parseEventQuery(params: URLSearchParams): { p: Record<string, unknown> } | { field_errors: Record<string, string> } {
  const p: Record<string, unknown> = {};
  const errors: Record<string, string> = {};
  const text = (name: string) => params.get(name)?.trim() || undefined;
  const number = (name: string) => {
    const value = text(name);
    if (value === undefined) return undefined;
    const parsed = Number(value);
    if (!Number.isFinite(parsed)) errors[name] = "not_a_number";
    return parsed;
  };
  const flag = (name: string) => {
    const value = text(name);
    if (value === undefined) return;
    if (value === "true" || value === "false") p[name] = value === "true";
    else errors[name] = "not_a_boolean";
  };

  p.city = text("city") ?? null;
  for (const name of ["from", "to"]) {
    const value = text(name);
    if (value === undefined) continue;
    const date = new Date(`${value}T00:00:00Z`);
    if (!/^\d{4}-\d{2}-\d{2}$/.test(value) || Number.isNaN(date.getTime()) || date.toISOString().slice(0, 10) !== value) {
      errors[name] = "not_a_date";
    } else {
      p[name] = value;
    }
  }
  const sports = text("sport");
  if (sports) p.sports = sports.split(",").map((s) => s.trim()).filter(Boolean);
  for (const name of ["language", "price", "view", "cursor"]) {
    const value = text(name);
    if (value !== undefined) p[name] = value;
  }
  flag("beginner");
  flag("available");
  const limit = number("limit");
  if (limit !== undefined) {
    if (Number.isInteger(limit)) p.limit = limit;
    else errors.limit = "not_an_integer";
  }

  const bbox = text("bbox");
  if (bbox !== undefined) {
    const parts = bbox.split(",").map(Number);
    if (parts.length !== 4 || !parts.every(Number.isFinite)) errors.bbox = "invalid";
    else p.bbox = { min_lat: parts[0], min_lng: parts[1], max_lat: parts[2], max_lng: parts[3] };
  }
  const lat = number("lat"), lng = number("lng"), radius = number("radius_km");
  if (lat !== undefined || lng !== undefined || radius !== undefined) {
    if (lat === undefined || lng === undefined || radius === undefined) errors.near = "lat_lng_radius_required";
    else if (!Number.isInteger(radius)) errors.radius_km = "not_an_integer";
    else p.near = { lat, lng, radius_km: radius };
  }

  return Object.keys(errors).length ? { field_errors: errors } : { p };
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
