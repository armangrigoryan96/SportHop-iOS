# API contract examples (iOS ↔ backend)

JSON examples the iOS app decodes. The backend must return exactly these field names.
They are decoded in unit tests (`SportHopTests/APIContractTests.swift`), so a change here
that the app can't read fails CI.

## `GET /v1/config` — public, no auth

Example: [`v1-config.example.json`](v1-config.example.json)

- `cities[].id`, `sports[].id` — stable slugs (shared data contract: "stable ID/slug").
- `names` — localized display names keyed by UI language code; `en` is the fallback.
- `timezone` — IANA identifier; `currency` — ISO 4217 code.
- `browsing_enabled` / `publishing_enabled` — per-city launch flags. Cities with
  `browsing_enabled: false` are hidden in the app. (Moscow activation is a separate release gate.)
- `feature_flags` — server feature flags, `name → bool`. Unknown flags are ignored by the app.
- Never contains secrets.

## `POST /v1/analytics/events` — first-party funnel events (proposed)

The handoff requires a first-party analytics table but doesn't name the route; this is the
iOS proposal — confirm with the backend.

Example body: [`v1-analytics-events.example.json`](v1-analytics-events.example.json)

- Allowed keys only: `event_name`, `city_id`, `sport_id`, `event_id`, `app_version`, `platform`, `timestamp`.
  The server should reject or drop anything else.
- Pseudonymous account ID: **not sent by the app.** The server attaches it from the
  `Authorization: Bearer` session when present; guest requests have none.
- Works for guests (no auth header). Batches of up to 20 events; the app retries a failed batch
  on the next flush, so the server may see occasional duplicates.
- Never contains biographies, chat, payment instructions, DOB, email or coordinates.

## Error envelope (all routes)

```json
{ "error": { "code": "EVENT_FULL", "message": "…", "field_errors": { "title": "…" } }, "request_id": "…" }
```

HTTP status → app error: 400 validation · 401 session · 403 permission · 404 unavailable ·
409 conflict (stale/full) · 429 rate limit · 503 transient.

## `GET /v1/me` — signed in (SC-02)

Example: [`v1-me.example.json`](v1-me.example.json) — real output of the backend's `api_me()`.

- `onboarding.next_step` — where the app resumes: `age_gate`, `consent_update`, `profile`,
  `photos`, `about`, `done`, `blocked` (under 18).
- `participation.ready` — may join/host (active account + approved photo); `missing` explains why not.
- Never contains DOB, email, provider name or device tokens.

## `PATCH /v1/me/onboarding` — signed in (SC-02)

Age gate (one request): `date_of_birth` (`yyyy-MM-dd`), `confirm_adult: true`,
`accepted_terms_version`, `accepted_privacy_version`, `acknowledged_guidelines_version`
(current versions from `/v1/config` → `legal_documents`). Then profile fields: `display_name`,
`home_city_id`, `sports`, `languages`, optional `about`, `countries_played`,
`show_countries_played`, `skip_steps` (`photos`, `about`, `countries_played`).
Returns the updated `/v1/me`. Errors: 400 `field_errors`, 403 `AGE_REQUIREMENT_NOT_MET`,
409 `AGE_GATE_REQUIRED` / `AGE_ALREADY_VERIFIED`.

## Other SC-02 routes

`DELETE /v1/me/devices/:installation_id` (sign-out), `POST /v1/me/identities/link-check`
(403 `REAUTHENTICATION_REQUIRED` if the sign-in is older than 10 minutes). See backend/README.md.

## Event authoring — signed in, host only (SC-05)

- `POST /v1/events` with header `Idempotency-Key: <uuid>` creates a draft. Any subset of fields;
  a retry with the same key returns the same draft.
- `PATCH /v1/events/:id` takes `{expected_version, …fields}` and returns 409 `VERSION_CONFLICT`
  (`field_errors.current_version`) when stale.
- `POST /v1/events/:id/publish` takes `{expected_version?}`. It creates the host membership and
  the chat. Publishing again returns the event. Limit: 5 publications a day (429).
- `POST /v1/events/:id/cancel` takes `{reason}` (1–500). It works until the end time and is safe
  to retry.
- `DELETE /v1/events/:id` deletes drafts only (409 `EVENT_NOT_DRAFT`).
- `GET /v1/events/:id/edit` returns the editor view, including private fields and
  `locked`/`editable`.
- `GET /v1/me/events?section=hosting` lists drafts plus upcoming hosted events.
- `GET /v1/venues?city_id=&q=` lists curated venues plus the caller's own earlier pins.

Fields: `title` (5–80), `description` (20–2000), `sport_id`, `city_id`, and `venue` as either
`{id}` or `{name, address, lat, lng}` (within 50 km of the city). Then `start_at`/`end_at` (ISO
with offset; future, within 90 days, 15 min–12 h), `capacity` (2–50 incl. host),
`beginner_friendly`, `event_languages` (1–5), `equipment_notes` (≤300), `booking_status`,
`payment_mode`, `price_minor` (integer; free forces 0), `cancellation_note` (≤500),
`waitlist_enabled`, `payment_instructions` (≤1000), and `external_group_url` (only
`https://t.me/…` or `https://chat.whatsapp.com/…`). Currency and timezone always come from the
city.

Once a participant other than the host is accepted, these fields are locked (409
`EVENT_LOCKED`): sport, city, venue, start/end, payment mode, price and cancellation terms.
Capacity can then only grow, and never drops below the accepted count. Editing is refused
after the start (409 `EVENT_STARTED`).
