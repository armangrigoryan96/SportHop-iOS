// Routing and envelopes for the `api` Edge Function. No Deno or Supabase imports here, so the
// logic runs under `node --test` too; index.ts wires in the real Supabase client.
//
// Business rules live in PostgreSQL functions (migrations/*_api_functions.sql). This layer only
// checks the session, parses the request, calls the function and maps its result to HTTP.

import { cleanJpeg } from "./jpeg.ts";
import { decryptDeep, encryptText } from "./message_crypto.ts";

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
  /** Revokes every session of the token's user, on all devices. */
  signOutEverywhere(token: string): Promise<void>;
  /** Private `profile-photos` bucket, accessed with the service role. */
  photos: PhotoStorage;
  /** Origins of the moderator web site, allowed to call /v1/admin/... from a browser. */
  adminOrigins?: string[];
  /** Ticket 26: encrypts chat texts before they reach the database. Without it nobody can post. */
  messageKey?: CryptoKey;
}

export interface PhotoStorage {
  /** One-time URL the app PUTs the JPEG to. */
  uploadUrl(key: string): Promise<string>;
  download(key: string): Promise<Uint8Array | null>;
  /** Overwrites the file at key. */
  upload(key: string, bytes: Uint8Array): Promise<void>;
  remove(keys: string[]): Promise<void>;
  signedUrl(key: string, seconds: number): Promise<string>;
  /** ~200 px JPEG for avatars from a cleaned photo; null if it can't be decoded. */
  thumbnail(jpeg: Uint8Array): Promise<Uint8Array | null>;
}

/** Avatar thumbnail next to the photo: `u/p.jpg` → `u/p.thumb.jpg`. */
export function thumbnailKey(key: string): string {
  return key.replace(/\.jpg$/, "") + ".thumb.jpg";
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
  // Deployed as /functions/v1/api/v1/...; the function sees /api/v1/...
  const path = new URL(request.url).pathname.replace(/^\/(functions\/v1\/)?api(?=\/)/, "").replace(/\/+$/, "");
  const method = request.method.toUpperCase();
  const admin = path.startsWith("/v1/admin/");
  let response: Response;
  try {
    response = admin ? await adminRoute(ctx, path, method) : await route(ctx, path, method);
  } catch {
    response = errorResponse(ctx, { status: 503, code: "TEMPORARILY_UNAVAILABLE", message: "Try again later" });
  }
  return admin ? withCors(ctx, response) : response;
}

async function route(ctx: Context, path: string, method: string): Promise<Response> {
  const { request } = ctx;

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

  // Ticket 28: the member's upcoming and past games.
  const games = path.match(new RegExp(`^/v1/profiles/(${UUID})/games$`, "i"));
  if (games && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const params = new URL(request.url).searchParams;
    const result = await ctx.backend.rpc("api_profile_games", {
      p_profile_id: games[1], p_when: params.get("when"), p_cursor: params.get("cursor"),
    }, session.token);
    if (result.error) return errorResponse(ctx, result.error);
    return json(ctx, 200, result);
  }

  // People in a city (ticket 14): opt-in setting, the list, and inviting someone to your event.
  if (path === "/v1/me/people" && method === "PUT") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_me_update_people", { payload: body }, session.token));
  }

  const people = path.match(/^\/v1\/cities\/([a-z0-9_]{2,40})\/people$/);
  if (people && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const params = new URL(request.url).searchParams;
    const result = await ctx.backend.rpc("api_city_people", {
      p_city_id: people[1],
      p_cursor: params.get("cursor"),
      p_sport_id: params.get("sport_id"),
      p_level: params.get("level"),
      p_when: params.get("when"),
    }, session.token);
    if (result.error) return errorResponse(ctx, result.error);
    return json(ctx, 200, result);
  }

  const invites = path.match(new RegExp(`^/v1/events/(${UUID})/invites$`, "i"));
  if (invites && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    if (typeof body.user_id !== "string" || !new RegExp(`^${UUID}$`, "i").test(body.user_id)) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "user_id must be a UUID", field_errors: { user_id: "invalid" } });
    }
    return fromRpc(ctx, await ctx.backend.rpc("api_event_invite", { p_event_id: invites[1], p_user_id: body.user_id }, session.token));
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

  // Ticket 30: the host's score after the end. The database checks sets and sides.
  const score = path.match(new RegExp(`^/v1/events/(${UUID})/score$`, "i"));
  if (score && (method === "PUT" || method === "DELETE")) {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    if (method === "DELETE") {
      return fromRpc(ctx, await ctx.backend.rpc("api_event_score_delete", { p_event_id: score[1] }, session.token));
    }
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_score_set", {
      p_event_id: score[1], p_sets: body.sets ?? null, p_side_a: body.side_a ?? null, p_side_b: body.side_b ?? null,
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
    // Ticket 24: member picks a private chat between the host and that member.
    const member = params.get("member");
    if (member !== null && !new RegExp(`^${UUID}$`, "i").test(member)) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid member", field_errors: { member: "invalid" } });
    }
    const result = await ctx.backend.rpc("api_event_messages", {
      p_event_id: messages[1], p_before: cursors.before, p_after: cursors.after, p_member: member,
    }, session.token);
    if (result.error) return errorResponse(ctx, result.error);
    return json(ctx, 200, await decryptDeep(ctx.backend.messageKey, result));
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
    const member = memberID(ctx, body);
    if (member instanceof Response) return member;
    const text = typeof body.text === "string" ? body.text : null;
    const sealed = await sealText(ctx, text);
    if (sealed instanceof Response) return sealed;
    return fromRpc(ctx, await ctx.backend.rpc("api_event_message_send", {
      p_event_id: messages[1], p_text: text, p_client_id: clientId, p_member: member, p_body: sealed,
    }, session.token));
  }

  const message = path.match(new RegExp(`^/v1/messages/(${UUID})$`, "i"));
  if (message && method === "DELETE") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_message_delete", { p_message_id: message[1] }, session.token));
  }

  // Ticket 25: editing an own message and reacting to any message.
  if (message && method === "PATCH") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    const text = typeof body.text === "string" ? body.text : null;
    const sealed = await sealText(ctx, text);
    if (sealed instanceof Response) return sealed;
    return fromRpc(ctx, await ctx.backend.rpc("api_message_edit", {
      p_message_id: message[1], p_text: text, p_body: sealed,
    }, session.token));
  }

  const reaction = path.match(new RegExp(`^/v1/messages/(${UUID})/reaction$`, "i"));
  if (reaction && method === "PUT") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    if (body.emoji !== null && typeof body.emoji !== "string") {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "emoji must be a string or null", field_errors: { emoji: "invalid" } });
    }
    return fromRpc(ctx, await ctx.backend.rpc("api_message_react", {
      p_message_id: reaction[1], p_emoji: body.emoji,
    }, session.token));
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
      const member = memberID(ctx, body);
      if (member instanceof Response) return member;
      return fromRpc(ctx, await ctx.backend.rpc("api_chat_read", {
        p_event_id: chatSetting[1], p_sequence: sequence, p_member: member,
      }, session.token));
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
    // ?size=thumb serves the avatar thumbnail; photos uploaded before it existed fall back to full size.
    const key = result.storage!.key!;
    const thumb = new URL(request.url).searchParams.get("size") === "thumb";
    const url = thumb
      ? await ctx.backend.photos.signedUrl(thumbnailKey(key), PHOTO_URL_SECONDS)
        .catch(() => ctx.backend.photos.signedUrl(key, PHOTO_URL_SECONDS))
      : await ctx.backend.photos.signedUrl(key, PHOTO_URL_SECONDS);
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

  // Account deletion (SC-10). Needs a recent sign-in. The account stops working at once and every
  // session is revoked; the worker removes the data afterwards. Repeating it is harmless.
  if (path === "/v1/me/delete-account" && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const authenticatedAt = lastAuthenticatedAt(session.claims);
    const age = authenticatedAt === null ? Infinity : ctx.now().getTime() / 1000 - authenticatedAt;
    if (age > RECENT_AUTH_SECONDS) {
      return errorResponse(ctx, { status: 403, code: "REAUTHENTICATION_REQUIRED", message: "Sign in again to delete your account" });
    }
    const result = await ctx.backend.serviceRpc("account_deletion_request", { p_user_id: session.userId });
    if (result.error) return errorResponse(ctx, result.error);
    await ctx.backend.signOutEverywhere(session.token);
    return json(ctx, 200, { data: result.data });
  }

  // Safety (SC-10). Reports go to moderators only; blocks are enforced by the database.
  if (path === "/v1/reports" && method === "POST") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    const targetId = typeof body.target_id === "string" && new RegExp(`^${UUID}$`, "i").test(body.target_id) ? body.target_id : null;
    if (!targetId) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid target_id", field_errors: { target_id: "invalid" } });
    }
    const text = (name: string) => (typeof body[name] === "string" ? body[name] : null);
    return fromRpc(ctx, await ctx.backend.rpc("api_report_create", {
      p_target_type: text("target_type"), p_target_id: targetId, p_reason: text("reason"), p_explanation: text("explanation"),
    }, session.token));
  }

  if (path === "/v1/me/reports" && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_me_reports", {}, session.token));
  }

  if (path === "/v1/me/blocks" && method === "GET") {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc("api_me_blocks", {}, session.token));
  }

  const block = path.match(new RegExp(`^/v1/me/blocks/(${UUID})$`, "i"));
  if (block && (method === "POST" || method === "DELETE")) {
    const session = await requireSession(ctx);
    if (session instanceof Response) return session;
    return fromRpc(ctx, await ctx.backend.rpc(method === "POST" ? "api_block" : "api_unblock", { p_user_id: block[1] }, session.token));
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

// Moderator web site (SC-10). Staff only, after the second factor (TOTP, session aal2); the
// database checks both again, and audits every read and decision.
async function adminRoute(ctx: Context, path: string, method: string): Promise<Response> {
  if (method === "OPTIONS") return new Response(null, { status: 204 });
  const session = await requireSession(ctx);
  if (session instanceof Response) return session;
  if (session.claims.aal !== "aal2") {
    return errorResponse(ctx, { status: 403, code: "MFA_REQUIRED", message: "Confirm the code from your authenticator app" });
  }
  const call = async (fn: string, args: Record<string, unknown>) => fromRpc(ctx, await ctx.backend.rpc(fn, args, session.token));
  const params = new URL(ctx.request.url).searchParams;
  const isUuid = (value: unknown): value is string => typeof value === "string" && new RegExp(`^${UUID}$`, "i").test(value);
  const text = (body: Record<string, unknown>, name: string) => (typeof body[name] === "string" ? body[name] : null);
  // A decision: {reason, report_id?}. report_id links it to a case.
  const readDecision = async (): Promise<Record<string, unknown> | Response> => {
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    if (body.report_id !== undefined && body.report_id !== null && !isUuid(body.report_id)) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid report_id", field_errors: { report_id: "invalid" } });
    }
    return { ...body, p_report_id: body.report_id ?? null, p_reason: text(body, "reason") };
  };

  if (path === "/v1/admin/me" && method === "GET") return call("api_admin_me", {});
  if (path === "/v1/admin/reports" && method === "GET") return call("api_admin_reports", { p_state: params.get("state") });
  if (path === "/v1/admin/users" && method === "GET") return call("api_admin_users", { p_q: params.get("q") });
  if (path === "/v1/admin/photos" && method === "GET") return call("api_admin_photos", { p_state: params.get("state") });
  if (path === "/v1/admin/metrics" && method === "GET") {
    const days = params.get("days");
    if (days !== null && !/^\d{1,3}$/.test(days)) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid days", field_errors: { days: "invalid" } });
    }
    return call("api_admin_metrics", { p_days: days === null ? null : Number(days) });
  }
  if (path === "/v1/admin/actions" && method === "GET") {
    const target = params.get("target_id");
    if (target !== null && !isUuid(target)) {
      return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid target_id", field_errors: { target_id: "invalid" } });
    }
    return call("api_admin_actions", { p_target_id: target });
  }

  const match = path.match(new RegExp(`^/v1/admin/(reports|users|events|messages|photos)/(${UUID})(?:/([a-z]+))?$`, "i"));
  if (!match) return errorResponse(ctx, { status: 404, code: "NOT_FOUND", message: "Not found" });
  const [, kind, id, command] = match;
  const key = `${method} ${kind}${command ? `/${command}` : ""}`;

  if (key === "GET reports") return call("api_admin_report", { p_report_id: id });
  if (key === "GET users") return call("api_admin_user", { p_user_id: id });
  if (key === "GET events") return call("api_admin_event", { p_event_id: id });
  if (key === "GET photos") {
    const result = await ctx.backend.rpc("api_admin_photo_access", { p_photo_id: id }, session.token);
    if (result.error) return errorResponse(ctx, result.error);
    const url = await ctx.backend.photos.signedUrl(result.storage!.key!, PHOTO_URL_SECONDS);
    const expiresAt = new Date(ctx.now().getTime() + PHOTO_URL_SECONDS * 1000).toISOString();
    return json(ctx, 200, { data: { id, url, expires_at: expiresAt } });
  }
  if (method === "POST" && kind === "reports" && ["note", "close", "reopen"].includes(command)) {
    const body = await readJsonObject(ctx);
    if (body instanceof Response) return body;
    return call("api_admin_report_update", { p_report_id: id, p_action: command, p_note: text(body, "note") });
  }

  const commands: Record<string, (args: Record<string, unknown>) => [string, Record<string, unknown>]> = {
    "POST messages/remove": (a) => ["api_admin_message_remove", { p_message_id: id, p_report_id: a.p_report_id, p_reason: a.p_reason }],
    "POST events/hide": (a) => ["api_admin_event_visibility", { p_event_id: id, p_hidden: true, p_report_id: a.p_report_id, p_reason: a.p_reason }],
    "POST events/unhide": (a) => ["api_admin_event_visibility", { p_event_id: id, p_hidden: false, p_report_id: a.p_report_id, p_reason: a.p_reason }],
    "POST events/cancel": (a) => ["api_admin_event_cancel", { p_event_id: id, p_report_id: a.p_report_id, p_reason: a.p_reason }],
    "POST photos/approve": (a) => ["api_admin_photo_review", { p_photo_id: id, p_decision: "approve", p_report_id: a.p_report_id, p_reason: a.p_reason }],
    "POST photos/reject": (a) => ["api_admin_photo_review", { p_photo_id: id, p_decision: "reject", p_report_id: a.p_report_id, p_reason: a.p_reason }],
    "POST users/suspend": (a) => ["api_admin_user_suspend", { p_user_id: id, p_report_id: a.p_report_id, p_reason: a.p_reason }],
    "POST users/reactivate": (a) => ["api_admin_user_reactivate", { p_user_id: id, p_report_id: a.p_report_id, p_reason: a.p_reason }],
    "PATCH events/attendance": (a) => ["api_admin_attendance", {
      p_event_id: id, p_user_id: a.user_id, p_attendance: typeof a.attendance === "string" ? a.attendance : null,
      p_report_id: a.p_report_id, p_reason: a.p_reason,
    }],
  };
  const handler = commands[key];
  if (!handler) return errorResponse(ctx, { status: 404, code: "NOT_FOUND", message: "Not found" });
  const args = await readDecision();
  if (args instanceof Response) return args;
  if (key === "PATCH events/attendance" && !isUuid(args.user_id)) {
    return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid user_id", field_errors: { user_id: "invalid" } });
  }
  const [fn, rpcArgs] = handler(args);
  return call(fn, rpcArgs);
}

// Lets the moderator site call /v1/admin/... from its own origin; other origins get no CORS headers.
function withCors(ctx: Context, response: Response): Response {
  const origin = ctx.request.headers.get("Origin");
  if (origin && ctx.backend.adminOrigins?.includes(origin)) {
    response.headers.set("Access-Control-Allow-Origin", origin);
    response.headers.set("Access-Control-Allow-Methods", "GET, POST, PATCH, OPTIONS");
    response.headers.set("Access-Control-Allow-Headers", "Authorization, Content-Type");
    response.headers.set("Access-Control-Expose-Headers", "X-Request-Id");
    response.headers.set("Access-Control-Max-Age", "600");
  }
  response.headers.append("Vary", "Origin");
  return response;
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
  // Optional: without a thumbnail, avatars just load the full photo.
  try {
    const thumb = await ctx.backend.photos.thumbnail(cleaned.bytes);
    if (thumb) await ctx.backend.photos.upload(thumbnailKey(key), thumb);
  } catch {
    // ignore
  }

  const committed = await ctx.backend.serviceRpc("photo_commit_upload", { p_upload_id: uploadId, p_owner_id: session.userId });
  if (!committed.error) await removeQuietly(ctx, committed.storage?.remove_keys);
  return fromRpc(ctx, committed);
}

// Leftover files are harmless (the bucket is private), so a failed removal never fails a request.
// Each photo's thumbnail goes with it.
async function removeQuietly(ctx: Context, keys: string[] | undefined) {
  if (!keys?.length) return;
  try {
    await ctx.backend.photos.remove(keys.flatMap((key) => [key, thumbnailKey(key)]));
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

/**
 * Text refused by the database filter (SQLSTATE SH400, detail = the API field) becomes a normal
 * 400 answer the apps can show next to the field; anything else stays an error. See
 * migrations/*_text_filter.sql.
 */
export function textRejection(error: { code?: string; details?: string | null }): RpcResult | null {
  if (error.code !== "SH400") return null;
  const field = error.details && /^[a-z_]{1,40}$/.test(error.details) ? error.details : "text";
  return {
    error: {
      status: 400, code: "TEXT_NOT_ALLOWED",
      message: "Remove offensive words or spam. If you think this is a mistake, contact support",
      field_errors: { [field]: "inappropriate" },
    },
  };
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

/** Optional `member_id` of a private chat (ticket 24): null when missing. */
function memberID(ctx: Context, body: Record<string, unknown>): string | null | Response {
  const value = body.member_id;
  if (value === undefined || value === null) return null;
  if (typeof value === "string" && new RegExp(`^${UUID}$`, "i").test(value)) return value;
  return errorResponse(ctx, { status: 400, code: "VALIDATION", message: "Invalid member_id", field_errors: { member_id: "invalid" } });
}

// Responses can carry stored chat texts (messages, report evidence): they leave decrypted.
async function fromRpc(ctx: Context, result: RpcResult): Promise<Response> {
  if (result.error) return errorResponse(ctx, result.error);
  return json(ctx, 200, { data: await decryptDeep(ctx.backend.messageKey, result.data) });
}

/** The stored form of a chat text. The database checks the plain text and keeps only this. */
async function sealText(ctx: Context, text: string | null): Promise<string | null | Response> {
  if (!ctx.backend.messageKey) {
    return errorResponse(ctx, { status: 503, code: "TEMPORARILY_UNAVAILABLE", message: "Try again later" });
  }
  return text === null ? null : await encryptText(ctx.backend.messageKey, text);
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
