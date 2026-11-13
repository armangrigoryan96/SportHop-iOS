# SportHop moderation site

Static page (no build step) for moderators: report queue, cases, members, events, decision log.
It talks only to the API's `/v1/admin/...` routes; the API and the database check the staff role
and the second factor on every call and audit each read and decision.

## Run locally

```sh
admin/serve.sh          # Dev project, http://localhost:5180
admin/serve.sh staging  # Staging project
```

`serve.sh` writes `admin/config.js` (gitignored) from `Config/<Env>.xcconfig`. It holds only
public values: the Supabase URL, the anon key and the API URL.

## Access

1. An operator grants the role in SQL (no app or site path can do it):
   `insert into public.staff_roles (user_id, role) values ('<auth user id>', 'moderator');`
2. The moderator signs in with the email of their SportHop account (the account must be active).
   Without custom SMTP the email has a link, not a code: the site's address (for example
   `http://localhost:5180/`) must be in Supabase → Authentication → URL Configuration → Redirect URLs.
3. On the first visit the site asks them to set up an authenticator app (TOTP). Every later sign-in
   asks for its code. Without it the API answers `403 MFA_REQUIRED`.

The session lives in the tab (`sessionStorage`); closing the tab signs out.

## Hosting later

Any static host works. Add its origin to the API's `ADMIN_ORIGINS` secret (comma-separated,
default `http://localhost:5180`), otherwise the browser blocks the calls (CORS).
