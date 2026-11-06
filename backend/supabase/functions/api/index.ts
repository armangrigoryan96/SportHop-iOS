// `api` Edge Function: /functions/v1/api/v1/... Deployed with verify_jwt = false because guest
// routes (config, analytics) have no session; protected routes verify the token in router.ts.
import { createClient } from "npm:@supabase/supabase-js@2.49.1";
import { type Backend, handle, type RpcResult } from "./router.ts";

const url = Deno.env.get("SUPABASE_URL")!;
const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;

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

const backend: Backend = {
  async verifyToken(token) {
    // Asks Supabase Auth, so revoked sessions and signed-out users are rejected too.
    const { data, error } = await client(token).auth.getUser(token);
    if (error || !data.user) return null;
    return { userId: data.user.id, claims: decodeClaims(token) };
  },
  async rpc(fn, args, token) {
    const { data, error } = await client(token).rpc(fn, args);
    if (error) throw new Error(`${fn}: ${error.code ?? ""} ${error.message}`);
    return data as RpcResult;
  },
};

Deno.serve((request) => handle(request, backend));
