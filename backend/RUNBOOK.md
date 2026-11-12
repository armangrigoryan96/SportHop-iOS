# Backend runbook: migrations, rollback, backup and restore

Needs Homebrew `postgresql@17` and `postgis`, and the Supabase CLI. Rehearse on Staging first.
Passwords live in the repo-root `.env` and are never committed.

`supabase link` from `backend/` points at the Dev project. To work on another project without
changing that link, copy `backend/supabase` to a temp folder and add `--workdir <folder>` to each
CLI command.

Connection for `psql`/`pg_dump` (session pooler; the direct host is IPv6-only on the Free plan):

```
export PGPASSWORD=<database password> PGSSLMODE=require
psql -h aws-1-eu-central-1.pooler.supabase.com -p 5432 -U postgres.<project-ref> -d postgres
```

## Apply migrations

```
supabase db push --remote
supabase migration list --remote
```

Then run the permission tests against that database. They roll back and leave nothing behind:

```
psql ... -v ON_ERROR_STOP=1 -f backend/supabase/tests/sc01_access_test.sql
psql ... -v ON_ERROR_STOP=1 -f backend/supabase/tests/sc02_onboarding_test.sql
```

## Deploy the API and auth settings

```
supabase functions deploy api --use-api --no-verify-jwt
```

Until custom SMTP exists, plain `supabase config push` fails on the email templates. Push from a
temp copy of `backend/supabase` with the `[api]`, `[db]`, `[db.seed]`, `[storage]`,
`[auth.rate_limit]` and `[auth.email.template.*]` sections removed, with the
`SUPABASE_AUTH_GOOGLE_*` variables from `.env` exported. Check `supabase config diff` first: it
must list only `auth.*`, and Google's client IDs must include both the Web and iOS IDs.

## Deploy and schedule the outbox worker

Generate a secret once per project and keep it in `.env`. Without it the worker answers 503.

```
supabase secrets set WORKER_SECRET=<secret>
supabase functions deploy worker --use-api --no-verify-jwt
```

Schedule it every minute from the SQL editor. The secret stays in Vault, not in the job text:

```sql
create extension if not exists pg_cron;
create extension if not exists pg_net;
select vault.create_secret('https://<project-ref>.supabase.co/functions/v1/worker', 'worker_url');
select vault.create_secret('<secret>', 'worker_secret');
select cron.schedule('outbox-worker', '* * * * *', $$
  select net.http_post(
    url := (select decrypted_secret from vault.decrypted_secrets where name = 'worker_url'),
    headers := jsonb_build_object('x-worker-secret',
      (select decrypted_secret from vault.decrypted_secrets where name = 'worker_secret')))
$$);
```

Stop it with `select cron.unschedule('outbox-worker');`. To check the backlog:
`select state, count(*), min(due_at) from public.outbox group by state;`. Rows in `failed` need a
person: fix the cause, then set them back to `pending`.

## Push notifications (APNs)

The worker sends pushes only when these secrets exist; without them it skips the push and the
inbox still works. They come from the paid Apple team (Keys → Apple Push Notifications service):

```
supabase secrets set APNS_KEY_ID=<key id> APNS_TEAM_ID=<team id> APNS_BUNDLE_ID=com.sporthop.app \
  APNS_ENVIRONMENT=sandbox APNS_PRIVATE_KEY="$(cat AuthKey_<key id>.p8)"
```

`sandbox` for builds installed from Xcode, `production` for TestFlight and the App Store. The app
also needs the Push Notifications capability (`aps-environment` entitlement) on that team.

## Moderators and the moderator site (SC-10)

The site is `admin/` (static, no build). Run it with `admin/serve.sh [dev|staging]` →
http://localhost:5180; details in `admin/README.md`. For a hosted copy add its origin to the API
secret `ADMIN_ORIGINS` (comma-separated) and to Authentication → URL Configuration → Redirect URLs.

Give each moderator a **separate** SportHop account for the site. When an account passes TOTP,
Supabase signs out its other sessions that did not, so a moderator using their everyday account
would be signed out of the app each time they open the site.

```sql
-- grant (the account must be active: finished onboarding)
insert into public.staff_roles (user_id, role) values ('<auth user id>', 'moderator');  -- or 'admin'
-- revoke
delete from public.staff_roles where user_id = '<auth user id>';
-- who has a role
select s.user_id, s.role, u.email from public.staff_roles s join auth.users u on u.id = s.user_id;
```

On the first visit the site enrols TOTP. A lost phone: delete the factor in Authentication →
Users → the user, then the site enrols a new one. Without SMTP, Supabase mails a sign-in link
instead of a code and allows only a few emails an hour; an operator can make a one-time link with
the secret key: `POST /auth/v1/admin/generate_link {"type": "magiclink", "email": ..., "redirect_to":
"http://localhost:5180/"}`. Before launch remove `http://localhost:5180/**` from Redirect URLs.

Response target: 24 hours; harassment and inappropriate content are listed first.

## Text filter rules (SC-10)

Rules are rows, no deploy needed. `word` matches the start of a word after normalization (lower
case, Cyrillic look-alikes and `0 @ $ 1 !` folded to letters, invisible characters dropped, runs of
three or more equal letters collapsed), so a stem catches its endings. `regex` is a
case-insensitive expression on the text; a broken one is refused when saved. Only changed text is
checked, so a new rule never blocks edits to other fields.

```sql
select id, kind, value, category, enabled, note from public.text_filter_rules order by id;
insert into public.text_filter_rules (kind, value, category, note) values ('word', '<stem>', 'abuse', '<why>');
update public.text_filter_rules set enabled = false where id = <id>;
select public.text_allowed('<sample text>');   -- try a text before relying on a rule
```

Avoid stems that start ordinary words (check EN and RU). Reports are never filtered.

## Account deletion jobs (SC-10)

`POST /v1/me/delete-account` makes the account inactive at once and queues an `account_deletion`
outbox job; the worker removes files, personal rows and the auth user, normally within a minute.

```sql
select state, count(*), min(requested_at) from public.deletion_jobs group by state;
select id, user_id, attempts, last_error from public.deletion_jobs where state = 'failed';
```

A `failed` job needs a person: fix the cause, then put the outbox row back to `pending`. The
promise to members is seven days.

## Release metrics (SC-10)

The moderator site → Metrics (7/30/90 days) shows sign-up completion, photo approval time,
request-to-acceptance, attendance (unknown kept apart from no-show), 30-day repeat attendance,
chat send failures reported by the apps, and the outbox and moderation backlogs. Test and demo
accounts (emails ending in `.test` or `.invalid`) are left out. The API error rate is not in the
database: Supabase → Edge Functions → `api` → Invocations (status codes), or Logs.

## Roll back

Each reversible migration has a script in `backend/supabase/rollback/`. Run them newest first, then
update the history. Without `--remote`, `repair` tries a local database and changes nothing.

```
psql ... -v ON_ERROR_STOP=1 -f backend/supabase/rollback/<version>_<name>.down.sql
supabase migration repair --remote --status reverted <version>
```

Rolling back a migration deletes the data in its tables. On production take a backup first and
prefer a forward fix.

## Back up and restore

The Free plan has no automatic backups, so production needs a paid plan or scheduled dumps.

```
pg_dump -h <pooler> -p 5432 -U postgres.<ref> -d postgres \
  -n public -n auth -n supabase_migrations \
  --no-owner --no-subscriptions --no-publications -f backup.sql
```

`pg_dump -n` doesn't include PostGIS, so create it in the target first. Restore into a separate
database, never over a live one:

```
psql ... -d postgres -c "create database restore_drill;"
psql ... -d restore_drill -c "create schema extensions; create extension postgis schema extensions;"
psql -X -h <pooler> -p 5432 -U postgres.<ref> -d restore_drill -f backup.sql
```

Two kinds of error are expected: `schema "public" already exists` and 18 lines of
`permission denied to change default privileges`. Any other error means the restore failed.

Verify row counts against the source, RLS on every public table, no table privileges for `anon`,
the list of functions `anon` can call, and the `on_auth_user_created` trigger.
Drop the database afterwards with `drop database restore_drill with (force);`, and delete the dump
because it contains personal data.
