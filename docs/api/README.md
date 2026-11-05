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

## Error envelope (all routes)

```json
{ "error": { "code": "EVENT_FULL", "message": "…", "field_errors": { "title": "…" } }, "request_id": "…" }
```

HTTP status → app error: 400 validation · 401 session · 403 permission · 404 unavailable ·
409 conflict (stale/full) · 429 rate limit · 503 transient.
