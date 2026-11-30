// Ticket 26: encrypts chat texts written before 20261201120000_encrypted_messages.sql — message
// bodies and the copies kept as report evidence. Safe to run again: encrypted texts are skipped.
// --decrypt turns them back into plain text (only before running that migration's rollback).
//
// Connects with psql (connection as in RUNBOOK.md, PGPASSWORD from .env):
//   PGHOST=<pooler> PGPORT=5432 PGUSER=postgres.<ref> PGDATABASE=postgres PGPASSWORD=... \
//   MESSAGE_KEY=... node backend/scripts/encrypt-messages.ts [--decrypt]
//
// MESSAGE_KEY must be the same value as the project's `api` function secret.
import { execFileSync } from "node:child_process";
import { CIPHER_PREFIX, decryptText, encryptText, importMessageKey } from "../supabase/functions/api/message_crypto.ts";

const keyBase64 = process.env.MESSAGE_KEY;
if (!keyBase64 || !process.env.PGHOST) throw new Error("Set MESSAGE_KEY and the PG* connection variables");
const key = await importMessageKey(keyBase64);
const decrypt = process.argv.includes("--decrypt");

const psql = (sql: string) => execFileSync("psql", ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1"], { input: sql, encoding: "utf8" });
const literal = (text: string) => `'${text.replaceAll("'", "''")}'`;

/** The new form of a text, or null when it already has that form. */
async function convert(text: string): Promise<string | null> {
  if (decrypt) {
    if (!text.startsWith(CIPHER_PREFIX)) return null;
    const plain = await decryptText(key, text);
    if (plain === null) throw new Error("A text was encrypted with another key");
    return plain;
  }
  return text.startsWith(CIPHER_PREFIX) ? null : encryptText(key, text);
}

const rows = JSON.parse(psql(`select json_build_object(
  'messages', (select coalesce(json_agg(json_build_object('id', id, 'text', body)), '[]') from public.messages
    where kind = 'user' and body is not null),
  'reports', (select coalesce(json_agg(json_build_object('id', id, 'text', evidence ->> 'body')), '[]') from public.reports
    where target_type = 'message' and evidence ? 'body'))`)) as Record<"messages" | "reports", { id: string; text: string }[]>;

const updates: string[] = [];
let messages = 0;
let reports = 0;
for (const row of rows.messages) {
  const body = await convert(row.text);
  if (body === null) continue;
  updates.push(`update public.messages set body = ${literal(body)} where id = '${row.id}';`);
  messages++;
}
for (const row of rows.reports) {
  const body = await convert(row.text);
  if (body === null) continue;
  updates.push(`update public.reports set evidence = jsonb_set(evidence, '{body}', to_jsonb(${literal(body)}::text)) where id = '${row.id}';`);
  reports++;
}
// One transaction: either every text changes or none.
if (updates.length) psql(`begin;\n${updates.join("\n")}\ncommit;`);
console.log(`${decrypt ? "decrypted" : "encrypted"}: ${messages} messages, ${reports} report copies`);
