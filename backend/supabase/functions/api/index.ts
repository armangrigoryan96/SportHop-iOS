// `api` Edge Function: /functions/v1/api/v1/... Deployed with verify_jwt = false because guest
// routes (config, analytics) have no session; protected routes verify the token in router.ts.
import { createClient } from "npm:@supabase/supabase-js@2.49.1";
import jpegJs from "npm:jpeg-js@0.4.4";
import { importMessageKey } from "./message_crypto.ts";
import { type Backend, handle, type RpcResult, textRejection } from "./router.ts";
import { type JpegCodec, makeThumbnail } from "./thumbnail.ts";

const url = Deno.env.get("SUPABASE_URL")!;
const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const service = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
// Ticket 26: without MESSAGE_KEY chats still read, but posting answers 503.
const messageKeyBase64 = Deno.env.get("MESSAGE_KEY");
const messageKey = messageKeyBase64 ? await importMessageKey(messageKeyBase64) : undefined;
const bucket = () => service.storage.from("profile-photos");
const jpegCodec: JpegCodec = {
  decode: (jpeg) => jpegJs.decode(jpeg, { useTArray: true, formatAsRGBA: true, maxResolutionInMP: 4 }),
  encode: (image, quality) => new Uint8Array(jpegJs.encode(image, quality).data),
};

function client(token: string | null) {
  return createClient(url, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: token ? { headers: { Authorization: `Bearer ${token}` } } : undefined,
  });
}

function decodeClaims(token: string): Record<string, unknown> {
  const payload = token.split(".")[1] ?? "";
  const base64 = payload.replace(/-/g, "+").replace(/_/g, "/");
  return JSON.parse(atob(base64.padEnd(base64.length + ((4 - (base64.length % 4)) % 4), "=")));
}

function fail(fn: string, error: { code?: string; message: string }): never {
  throw new Error(`${fn}: ${error.code ?? ""} ${error.message}`);
}

const backend: Backend = {
  async verifyToken(token) {
    // Asks Supabase Auth, so revoked sessions and signed-out users are rejected too.
    const { data, error } = await client(token).auth.getUser(token);
    if (error || !data.user) return null;
    return { userId: data.user.id, claims: decodeClaims(token) };
  },
  async rpc(fn, args, token) {
    const { data, error } = await client(token).rpc(fn, args);
    if (error) return textRejection(error) ?? fail(fn, error);
    return data as RpcResult;
  },
  async serviceRpc(fn, args) {
    const { data, error } = await service.rpc(fn, args);
    if (error) return textRejection(error) ?? fail(fn, error);
    return (data ?? {}) as RpcResult;
  },
  async signOutEverywhere(token) {
    const { error } = await service.auth.admin.signOut(token, "global");
    if (error) throw error;
  },
  photos: {
    async uploadUrl(key) {
      const { data, error } = await bucket().createSignedUploadUrl(key);
      if (error) throw error;
      return data.signedUrl;
    },
    async download(key) {
      const { data, error } = await bucket().download(key);
      if (error || !data) return null;
      return new Uint8Array(await data.arrayBuffer());
    },
    async upload(key, bytes) {
      const { error } = await bucket().upload(key, bytes, { contentType: "image/jpeg", upsert: true });
      if (error) throw error;
    },
    async remove(keys) {
      const { error } = await bucket().remove(keys);
      if (error) throw error;
    },
    async signedUrl(key, seconds) {
      const { data, error } = await bucket().createSignedUrl(key, seconds);
      if (error) throw error;
      return data.signedUrl;
    },
    async thumbnail(jpeg) {
      return makeThumbnail(jpeg, jpegCodec);
    },
  },
  // Comma-separated; the local moderator site by default.
  messageKey,
  adminOrigins: (Deno.env.get("ADMIN_ORIGINS") ?? "http://localhost:5180").split(",").map((o) => o.trim()).filter(Boolean),
};

Deno.serve((request) => handle(request, backend));
