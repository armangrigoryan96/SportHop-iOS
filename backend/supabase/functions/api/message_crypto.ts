// Ticket 26: chat texts are stored encrypted (AES-256-GCM). The key lives only in the `api`
// function's secret MESSAGE_KEY, never in the database, so a table view, SQL access or a backup
// shows `enc1:...` and nothing readable. No Deno imports: runs under `node --test` too.

export const CIPHER_PREFIX = "enc1:";

/** MESSAGE_KEY is 32 random bytes in base64 (`openssl rand -base64 32`). */
export function importMessageKey(base64: string): Promise<CryptoKey> {
  const raw = Uint8Array.from(atob(base64.trim()), (c) => c.charCodeAt(0));
  if (raw.length !== 32) throw new Error("MESSAGE_KEY must be 32 bytes in base64");
  return crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}

/** `enc1:` + base64(12-byte IV + ciphertext with tag). */
export async function encryptText(key: CryptoKey, text: string): Promise<string> {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, key, new TextEncoder().encode(text)));
  const out = new Uint8Array(iv.length + sealed.length);
  out.set(iv);
  out.set(sealed, iv.length);
  let binary = "";
  for (const byte of out) binary += String.fromCharCode(byte);
  return CIPHER_PREFIX + btoa(binary);
}

/** The text, or null if it isn't a ciphertext made with this key. */
export async function decryptText(key: CryptoKey, value: string): Promise<string | null> {
  if (!value.startsWith(CIPHER_PREFIX)) return null;
  try {
    const bytes = Uint8Array.from(atob(value.slice(CIPHER_PREFIX.length)), (c) => c.charCodeAt(0));
    const plain = await crypto.subtle.decrypt({ name: "AES-GCM", iv: bytes.slice(0, 12) }, key, bytes.slice(12));
    return new TextDecoder().decode(plain);
  } catch {
    return null;
  }
}

/** Replaces every `enc1:` string in a JSON value with its text; anything else stays as it is. */
export async function decryptDeep(key: CryptoKey | undefined, value: unknown): Promise<unknown> {
  if (typeof value === "string") {
    if (!key || !value.startsWith(CIPHER_PREFIX)) return value;
    return (await decryptText(key, value)) ?? value;
  }
  if (Array.isArray(value)) return Promise.all(value.map((item) => decryptDeep(key, item)));
  if (value && typeof value === "object") {
    const out: Record<string, unknown> = {};
    for (const [name, item] of Object.entries(value)) out[name] = await decryptDeep(key, item);
    return out;
  }
  return value;
}
