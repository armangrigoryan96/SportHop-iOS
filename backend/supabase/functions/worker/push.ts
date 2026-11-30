// Push delivery for outbox kinds `push` and `reminder` (SC-09). The database decides whether a push
// is still wanted and returns the owner's tokens; this file only talks to the providers.
//
// Lock-screen content is a localization key the app resolves plus the public event title. No chat
// text, payment details, reasons or profile fields are ever sent.

import type { Handler } from "./worker.ts";

export type PushTarget = { installation_id: string; platform: "ios" | "android"; token: string };
export type PreparedPush =
  | { deliver: false; reason: string }
  | { deliver: true; type: string; event_id: string; title: string; tokens: PushTarget[] };

export type PushMessage = {
  /** Localization key in the app, `push.<type>`. */
  bodyKey: string;
  title: string;
  eventId: string;
  type: string;
  /** Same for every attempt of one job, so a retried push replaces the shown one instead of adding another. */
  collapseId: string;
};

export type SendResult = { status: "sent" } | { status: "unregistered" } | { status: "retry"; error: string };

export interface PushSender {
  platform: PushTarget["platform"];
  send(token: string, message: PushMessage): Promise<SendResult>;
}

export type PushStore = {
  prepare(outboxId: string): Promise<PreparedPush>;
  unregistered(installationId: string, token: string): Promise<void>;
};

const KNOWN_TYPES = new Set([
  "join_request", "request_accepted", "request_declined", "request_expired", "member_removed", "member_left",
  "waitlist_place_open", "event_cancelled", "event_updated", "payment_updated", "payment_reported",
  "chat_activity", "reminder_24h", "reminder_2h", "event_invite", "member_joined",
]);

export function pushMessage(prepared: Extract<PreparedPush, { deliver: true }>, collapseId: string): PushMessage {
  return {
    bodyKey: KNOWN_TYPES.has(prepared.type) ? `push.${prepared.type}` : "push.generic",
    title: prepared.title,
    eventId: prepared.event_id,
    type: prepared.type,
    collapseId,
  };
}

// A platform without a configured provider is skipped: the inbox item is already there. Any token
// that failed for a transient reason fails the whole job, which the outbox retries with backoff.
export function pushHandler(store: PushStore, senders: PushSender[]): Handler {
  return async (row) => {
    const prepared = await store.prepare(row.id);
    if (!prepared.deliver) return;
    const message = pushMessage(prepared, row.id);
    const errors: string[] = [];
    for (const target of prepared.tokens) {
      const sender = senders.find((s) => s.platform === target.platform);
      if (!sender) continue;
      let result: SendResult;
      try {
        result = await sender.send(target.token, message);
      } catch (error) {
        result = { status: "retry", error: error instanceof Error ? error.message : "send failed" };
      }
      if (result.status === "unregistered") await store.unregistered(target.installation_id, target.token);
      if (result.status === "retry") errors.push(result.error);
    }
    if (errors.length) throw new Error(`push: ${errors.length} of ${prepared.tokens.length} failed: ${errors[0]}`);
  };
}

// APNs with a token-based (.p8) key. https://developer.apple.com/documentation/usernotifications
export type ApnsConfig = { keyId: string; teamId: string; privateKey: string; bundleId: string; sandbox: boolean };

const UNREGISTERED_REASONS = new Set(["BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"]);
const JWT_SECONDS = 50 * 60; // Apple accepts a provider token for up to an hour.

export function apnsSender(config: ApnsConfig, fetcher: typeof fetch = fetch, now: () => number = Date.now): PushSender {
  const host = config.sandbox ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com";
  let cached: { jwt: string; issuedAt: number } | null = null;
  let key: Promise<CryptoKey> | null = null;

  async function providerToken(): Promise<string> {
    const issuedAt = Math.floor(now() / 1000);
    if (cached && issuedAt - cached.issuedAt < JWT_SECONDS) return cached.jwt;
    key ??= importP8(config.privateKey);
    const header = base64url(JSON.stringify({ alg: "ES256", kid: config.keyId }));
    const claims = base64url(JSON.stringify({ iss: config.teamId, iat: issuedAt }));
    const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, await key,
      new TextEncoder().encode(`${header}.${claims}`));
    cached = { jwt: `${header}.${claims}.${base64url(new Uint8Array(signature))}`, issuedAt };
    return cached.jwt;
  }

  return {
    platform: "ios",
    async send(token, message) {
      const response = await fetcher(`${host}/3/device/${encodeURIComponent(token)}`, {
        method: "POST",
        headers: {
          authorization: `bearer ${await providerToken()}`,
          "apns-topic": config.bundleId,
          "apns-push-type": "alert",
          "apns-priority": "10",
          "apns-collapse-id": message.collapseId,
          "content-type": "application/json",
        },
        body: JSON.stringify(apnsPayload(message)),
      });
      if (response.ok) return { status: "sent" };
      let reason = "";
      try {
        reason = ((await response.json()) as { reason?: string }).reason ?? "";
      } catch {
        // no body
      }
      if (response.status === 410 || (response.status === 400 && UNREGISTERED_REASONS.has(reason))) {
        return { status: "unregistered" };
      }
      if (response.status === 403 && reason === "ExpiredProviderToken") cached = null;
      return { status: "retry", error: `APNs ${response.status} ${reason}`.trim() };
    },
  };
}

export function apnsPayload(message: PushMessage) {
  return {
    aps: {
      alert: { title: message.title, "loc-key": message.bodyKey },
      sound: "default",
      "thread-id": message.eventId,
    },
    event_id: message.eventId,
    type: message.type,
  };
}

async function importP8(pem: string): Promise<CryptoKey> {
  const body = pem.replace(/-----(BEGIN|END) PRIVATE KEY-----/g, "").replace(/\s+/g, "");
  const der = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
  return crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
}

function base64url(input: string | Uint8Array): string {
  const bytes = typeof input === "string" ? new TextEncoder().encode(input) : input;
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
