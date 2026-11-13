# SportHop backend (Supabase)

Linked to one cloud project (Dev level). The status of each deploy is kept outside the repo.
Don't run plain `supabase config push`: without custom SMTP the email templates fail the whole push.

```
supabase/
  config.toml                 Supabase CLI config (auth providers, OTP, manual linking)
  migrations/                 schema, RLS (deny by default), API functions
  functions/api/              Edge Function `api` → /functions/v1/api/v1/...
  functions/worker/           Edge Function `worker`: delivers outbox rows on a schedule
  rollback/                   down scripts (see RUNBOOK.md)
  templates/email-code.html   6-digit email code (EN/RU)
  tests/                      SQL tests (+ local Supabase stub)
scripts/test-db.sh            runs migrations + SQL tests on a throwaway local PostgreSQL
```

## Tests (no Docker, no cloud)

```
backend/scripts/test-db.sh                       # needs Homebrew postgresql@17 and postgis
node --test backend/supabase/functions/          # Node 23+ runs the TypeScript directly
```

## Routes (SC-01/SC-02)

| Route | Auth | Database function |
|---|---|---|
| `GET /v1/config` | guest | `api_config()` — cities, sports, flags, current legal document versions |
| `POST /v1/analytics/events` | guest or user | `api_record_analytics(jsonb)` — allowlisted fields, account from session |
| `GET /v1/me` | user | `api_me()` — own account, onboarding `next_step`, participation readiness; no DOB/email |
| `PATCH /v1/me/onboarding` | user | `api_me_update_onboarding(jsonb)` — age gate, consents, profile fields |
| `DELETE /v1/me/devices/:installation_id` | user | `api_me_unregister_device(text)` — called on sign-out |
| `POST /v1/me/identities/link-check` | user | 403 `REAUTHENTICATION_REQUIRED` unless signed in within 10 min |

Business rules live in the SQL functions, so they hold even if PostgREST RPC is called directly.
Contract examples for the apps: `docs/api/`.

## Shared entities (SC-01)

All tables from the shared data contract exist with RLS on and no client privileges. Later tickets
add commands. Reads go through `api_event_summary` (guest-safe), `api_event_private`,
`api_event_roster`, `api_event_messages` and `api_mod_read_report`; they have no routes yet.
Moderators have no general access to private event data; case reads are audited.
Staff roles can only be granted by an operator in the database.

## Rules worth knowing

- **Age gate:** DOB + 18+ confirmation + current terms/privacy/guidelines versions in one PATCH.
  Under 18 → `403 AGE_REQUIREMENT_NOT_MET`, account `age_rejected`, DOB not stored, no profile.
  A CHECK constraint also prevents an active account without age verification.
- **Activation:** profile becomes discoverable (`account_state = active`) only after the age gate
  and display name, home city, ≥1 sport, ≥1 language. Joining/hosting additionally needs one
  photo that is approved or still in review (`participation.ready`; SC-10).
- **Apple name:** stored from auth metadata only when supplied; later sign-ins without a name
  never overwrite it. Apple private-relay emails are normal identities.
- **Identities / linking (documented Supabase behavior):** Supabase links a new sign-in to an
  existing user automatically only when both identities have an email *verified by the provider*.
  The app never sends an email to merge accounts. Manual linking (`enable_manual_linking`) is used
  only from the app's "Sign-in methods" screen with the provider's own ID token (proof of
  ownership), after `link-check` confirms a recent sign-in. Supabase refuses to unlink the last
  identity (`single_identity_not_deletable`); the app hides that button too.
  Limitation: Supabase itself doesn't enforce the 10-minute rule on its linking endpoint.
- New functions in `public` get EXECUTE for anon/authenticated by default in Supabase —
  every migration must revoke and grant explicitly (see the end of `*_api_functions.sql`).

## Safety and moderation (SC-10)

- **Reports and blocks** are member commands (`docs/api/README.md`). A block is enforced by the
  database wherever the other member could appear; a report only opens a case.
- **Moderator API** `/v1/admin/...` serves the web site in `admin/`. Every call needs a staff role
  (`staff_roles`, granted by an operator in SQL), an active account and a session that passed TOTP
  (`aal2`); the router and the SQL functions both check. Decisions are `moderation_actions` rows
  plus `audit_logs`; reading a case, a member, an event or a photo is audited too.
- **Photos** wait for review (`pending`); others see only `approved` ones.
- **Text filter:** rules in `text_filter_rules`, enforced by triggers on every write of member text
  (SQLSTATE `SH400` → `400 TEXT_NOT_ALLOWED`). See RUNBOOK.md.
- **Account deletion:** `account_deletion_*` functions + the worker (`functions/worker/deletion.ts`).
- **Metrics:** `api_admin_metrics(days)`, aggregates only, test accounts (`*.test`, `*.invalid`)
  excluded.

## Later, when the cloud project exists

`supabase link --project-ref <ref>` → `supabase db push` → `supabase functions deploy api`,
set secrets `SUPABASE_AUTH_GOOGLE_*`, `SUPABASE_AUTH_APPLE_*`, SMTP and CAPTCHA.
