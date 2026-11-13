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
- `support_email` — address for Settings → Contact support (row `support_email` in
  `app_settings`; change it there, no app release needed). May be null; the app then hides the row.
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
- `GET /v1/me/events?section=hosting` lists drafts plus upcoming hosted events (cards since SC-07).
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

## Joining, roster and payments — signed in (SC-06)

Every command locks the event row, so concurrent approvals never overbook. Each one is safe to
retry: there is one membership per event and member, and repeating a command returns the current
state without a second notification.

- `POST /v1/events/:id/requests` takes `{note}` (≤300) and returns the caller's membership:
  `pending` while a place remains, `waitlisted` when full and the waitlist is on, otherwise 409
  `EVENT_FULL`. Refused with 403 `PROFILE_INCOMPLETE` / `ACCOUNT_NOT_ACTIVE`, 409 `IS_HOST`,
  `EVENT_STARTED`, `EVENT_CANCELLED`, `REQUEST_NOT_ALLOWED` (declined or removed before), 429
  after 30 a day. A member who left may ask again before the start.
- `GET /v1/events/:id/requests` (host only) returns `{capacity, participant_count, requests[]}`.
  Each request has `user_id, status, request_note, requested_at, display_name, photo_id,
  about_preview, sports, languages`. Pending requests come first, then the waitlist oldest first.
- `POST /v1/events/:id/members/:user_id/decision` (host only) takes `{decision: accept|decline|remove,
  reason?}`. `remove` needs a reason (1–200), and only the host ever sees it. `accept` rechecks
  capacity (409 `EVENT_FULL` with `field_errors.participant_count`/`capacity`), the start time and
  the member's account.
- `POST /v1/events/:id/leave` withdraws a pending or waitlisted request, or gives up an accepted
  place. Payment records are never reset. When a place opens and people are waiting, the host is
  notified; nobody is admitted automatically.
- `GET /v1/events/:id/payments`: the host gets every record (`user_id, status, updated_at,
  updated_by, display_name, photo_id, membership_status`). A participant gets only their own
  record, and keeps it for 30 days after the event ends, even after leaving.
- `PATCH /v1/events/:id/payments/:user_id` takes `{status}`. The host may set `unconfirmed` or
  `host_confirmed`. The participant may set only their own record to `participant_reported`, and
  409 `PAYMENT_CONFIRMED` stops them overwriting the host's confirmation.

`GET /v1/events/:id` now also returns `private` (`payment_instructions`, `external_group_type`,
`external_group_url`) for the host and accepted members only, plus `viewer.membership_status`,
`viewer.payment_status` (own) and `viewer.request_count` (host). Open requests turn `expired`
at the start time. Payment status is coordination only, never bank verification, and attendance
is a separate field.

## My events, attendance, feedback and duplicate — signed in (SC-07)

- `GET /v1/me/events?section=upcoming|hosting|past|hosted_past&cursor=` returns cards. The server
  decides which tab each event goes in, and every event appears in exactly one:
  - `upcoming`: participant places that are accepted until the end, or pending/waitlisted until
    the start. Soonest first.
  - `hosting`: drafts (last edited first), then the host's own events until the end. Comes whole,
    with no cursor.
  - `past`: everything else, latest first. That is ended or cancelled events, plus declined,
    removed, left (also a withdrawn future event) and expired memberships.
  - `hosted_past`: only the caller's own hosted history.

  Pages hold 20 cards, with `next_cursor` while more remain. A card is the Discover event JSON
  plus `role` (host|participant), `membership_status`, `phase`
  (draft|upcoming|in_progress|ended|cancelled), `cancelled_at`, `updated_at`, `request_count` and
  `attendance_open` (host only), `attendance` (the caller's own mark, null while unknown) and
  `feedback` (open|answered|null). Drafts may have null title, times, sport and venue.
- `PATCH /v1/events/:id/attendance` takes `{user_id, attendance: attended|no_show|unknown}`. It is
  for the host only, for accepted participants, from the end until 7 days later. Errors are 409
  `EVENT_NOT_ENDED`, `ATTENDANCE_CLOSED` and `EVENT_CANCELLED`; anyone else gets 404. Every change
  is audited. A mark never touches payment records, and there is no public score.
- `POST /v1/events/:id/feedback` takes `{answer: yes|no|skip}`, answering "Would you play with
  this group again?". It is for accepted participants after the end (up to 30 days; otherwise 409
  `FEEDBACK_CLOSED`). The first answer stands, and repeating returns it. Answers are stored for
  aggregate product feedback only.
- `POST /v1/events/:id/duplicate` (host only, `Idempotency-Key` header) returns a new draft in
  the editor view. It copies the descriptive public fields and the venue. It clears start/end,
  resets booking to `not_yet_reserved` (unless `not_needed`) and clears payment instructions and
  the group link. Members, messages and payment records are not copied. A retry with the same key
  returns the same draft.

`GET /v1/events/:id` now also returns `roster[].attendance` (host view only),
`viewer.attendance_open` (host), `viewer.attendance` (own mark) and `viewer.feedback`. Events end
at their end time. A worker later saves `completed`, but nothing waits for it.

## Event chat — signed in, host and accepted members (SC-08)

Access is the same as `private` on the event: host and accepted members, ending at once on
removal, leaving or suspension. Others get 404. The chat is writable while the event is
published and not ended. After the end or a cancellation it stays read-only for 30 days, then
404, and the worker deletes the messages (reported ones are kept as evidence). New members read
the whole history from publication.

- `GET /v1/me/chats` lists every chat the caller can open, most recent activity first:
  `event_id, title, sport_id, city_id, start_at, end_at, timezone, phase, role, read_only,
  available_until, last_activity_at, last_sequence, last_read_sequence, unread_count, muted`. No
  message text.
- `GET /v1/events/:id/messages` returns the latest 30, oldest first. `?before=<sequence>` returns
  the 30 just older; `next_cursor` (the oldest sequence on the page) is present while more exist.
  `?after=<sequence>` returns what came after, for catching up after a reconnect (`next_cursor` =
  the newest sequence when the page is full). Message: `id, event_id, sequence, kind
  (user|system), author {id, display_name, photo_id}?, mine, body?, removed, created_at,
  client_message_id?` (own messages only). A tombstone has `removed: true` and no `body`.
  System messages have no author, and their `body` is a code: `event_cancelled`,
  `event_time_changed`, `event_venue_changed`. Messages by members the caller blocked are left
  out.
- `POST /v1/events/:id/messages` takes `{text, client_message_id}`. `text` is 1–2000 characters
  (not only whitespace), plain text. The message is stored before the answer. Retrying with the
  same `client_message_id` returns the stored message, never a copy. Reusing one in another event
  gives 409 `CONFLICT`. Membership is rechecked on every attempt. Other errors: 409
  `CHAT_READ_ONLY`, 429 `RATE_LIMITED` (20 a minute). Sending moves the sender's read position to
  their message.
- `DELETE /v1/messages/:id` deletes an own message for everyone and leaves a tombstone. Repeating
  it is harmless. No editing in v1.
- `POST /v1/messages/:id/hide` is "delete for me". It hides any user message (own, others' or a
  tombstone) from the caller's view only, on every device. History, unread counts and the chat
  list then skip it. Others see no change. Repeating it is harmless.
- `PATCH /v1/events/:id/chat-read` takes `{last_read_sequence}`. It only moves forward, never past
  the last message. It returns `{last_read_sequence, unread_count}`.
- `PATCH /v1/events/:id/chat-mute` takes `{muted}`. Unread counts and mute live on the server, so
  they survive reinstall and sign-in.

**Realtime (Supabase Postgres Changes, user JWT):** subscribe to `public.messages` (filter
`event_id=eq.<id>`) and to `public.event_memberships` (own rows). Every change is checked for
every subscriber against the same rules as the API, so a removed member gets nothing more on an
already open socket. Payloads carry only `id, event_id, sequence, kind, created_at, removed_at`
(messages) or `id, event_id, user_id, status` (own membership). They never carry text. On an
INSERT, fetch `?after=<last sequence>`. On an UPDATE with `removed_at`, show a tombstone. When
the own membership is no longer `accepted`, close the chat, clear its cache and show it as
unavailable. A 404 from any chat route means the same.

The Telegram/WhatsApp link stays in `GET /v1/events/:id` → `private.external_group_url`. Since
SC-08, `private` is present whenever the caller may read it (host and accepted members), even if
the host never added payment details (`payment_instructions: ""`, no link).

## Notifications, reminders and links — signed in (SC-09)

The inbox is the durable record, kept on the server and the same on every device. Pushes are
best-effort on top of it: permission off, a bad token or a provider outage never loses an inbox
item or blocks an event action. A retried command adds no second item.

- `GET /v1/me/notifications?cursor=` returns 20 items, newest first, plus `unread_count` next to
  `data` and `next_cursor` while more exist. Item: `id, type, created_at, read_at?, event?`, where
  `event` is `{id, title, sport_id, start_at, end_at, timezone, status}`, or `null` once the event
  is hidden from the owner. Types: `join_request`, `request_accepted`, `request_declined`,
  `request_expired`, `member_removed`, `member_left`, `waitlist_place_open`, `event_cancelled`,
  `event_updated`, `payment_updated`, `payment_reported`, `chat_activity`, `reminder_24h`,
  `reminder_2h`. Clients show unknown types as a generic event update.
- `PATCH /v1/me/notifications/read` takes `{ids: [uuid, …]}` (up to 100), or `{}` for all. It
  returns `{unread_count}`. Reading a chat up to its last message clears its `chat_activity` item.
- `GET` / `PATCH /v1/me/notification-settings` with `{event_updates, reminders, chat_messages}`
  (booleans; PATCH takes any of them). These switch pushes only; inbox items stay. A single chat
  is muted with `chat-mute` (SC-08): a muted chat gets no inbox item and no push.
- `POST /v1/me/devices` takes `{installation_id, platform: ios|android, token}`. One row per app
  installation; signing in with another account on the same phone moves it, and the same token
  on another installation is dropped there. Call it after every sign-in and whenever the platform
  hands out a new token. `DELETE /v1/me/devices/:installation_id` on sign-out (SC-02).

**Chat activity:** one item per member and event; a new message moves it to the top and makes it
unread again. At most one push a minute, sent a minute after the first unpushed message. The author, muted chats
and blocked authors get nothing. No text is stored in jobs or sent.

**Reminders:** 24 h and 2 h before the start, for accepted members and the host, only for slots
still ahead when they were accepted (a late join gets no missed reminder). Leaving, removal,
cancellation or a new start time drops the pending ones. The item appears when the reminder is
due.

**Push content:** APNs `alert.title` is the public event title, `alert.loc-key` is
`push.<type>` (the app has the words, the same as the inbox), plus `event_id` and `type` in the
payload. No chat text, payment details, reasons or profile fields. The worker rechecks account,
event state and version, membership, mute and settings just before sending, retries transient
failures with backoff, stops after 5 attempts (left `failed` for an operator) and removes tokens
the provider reports as unregistered. Android (FCM) has no sender yet.

**Links:** `sporthop://events/<uuid>` opens the event, `sporthop://events/<uuid>/chat` its chat.
Only a UUID is read from the link. A tapped push opens the chat for `chat_activity`, otherwise
the event. Guests open events directly; a chat asks to sign in first and opens afterwards.
Universal links on the owner's domain and the web event page wait for the domain.

## Safety, moderation, text filter and account deletion — signed in (SC-10)

**Reports.** `POST /v1/reports` takes `{target_type: user|event|message|photo, target_id,
reason, explanation?}`. Reasons: `spam`, `harassment`, `inappropriate_content`,
`misleading_event`, `payment_dispute`, `other`; explanation up to 1000 characters. Only things the
reporter can see may be reported (else 404); reporting the same thing again while the case is open
returns that case; at most 5 reports an hour (429). The answer is `{id, target_type, target_id,
reason, state, created_at, updated_at}`, never the evidence. `GET /v1/me/reports` lists the
member's own reports (newest 100) with `state`: `open`, `in_review`, `closed`. A report never bans
anyone by itself; a moderator decides.

**Blocks.** `POST` / `DELETE /v1/me/blocks/:user_id`, `GET /v1/me/blocks` → `[{user_id,
display_name, blocked_at}]` (names stay visible here so the member can unblock). The server hides
the other person everywhere: profile (404), rosters, chat messages, requests, Discover. Blocking a
host leaves that host's upcoming events (the answer has `left_events`; ask first). A host who
blocks a participant removes them from the host's upcoming events. Two ordinary participants of one
event both stay. `GET /v1/events/:id` → `viewer.blocked_member_present` is true when a blocked
member is accepted there; show a notice. Neither side is told.

**Photo review.** New photos are `review_status: "pending"` until a moderator approves them; until
then only the owner sees them. A pending photo is enough to join and host
(`participation.ready`); a `rejected` one is not (`missing: ["approved_photo"]`, the key kept its
name). `rejection_reason` is `"guidelines"`; show "Not approved" and let the member upload another.
Photos uploaded before SC-10 stay approved. Reload `/v1/me` when the app comes to the foreground
and on the profile tab: review happens on the server.

**Text filter.** Obvious abuse and spam in member-written text is refused on the server: profile
`display_name`, `about`, `neighborhood`, `pronouns`; event `title`, `description`,
`equipment_notes`, `cancellation_note`, `venue`, cancel `reason`; chat `text`; join request
`note`. The answer is `400 TEXT_NOT_ALLOWED` with `field_errors: {<field>: "inappropriate"}`.
Show it at the field ("Remove offensive words or spam."), or for chat as the failed message's
error. Rules change on the server without an app release. Reports are not filtered.

**Account deletion.** `POST /v1/me/delete-account` (no body) needs a sign-in no older than 10
minutes, else `403 REAUTHENTICATION_REQUIRED` (sign in again, then retry). The answer is
`{state: "deletion_requested", requested_at, job_id}`; repeating it returns the same job. At once:
the account stops working, upcoming hosted events are cancelled (participants notified), upcoming
places are given up, push tokens are dropped and every session is revoked. Clear local data and
show "account deleted". The worker removes the personal data and the sign-in identities within
seven days; past events show the host as "Deleted member".

**Analytics.** `message_send_failed` (with `event_id`) when a chat message fails to send; the
release metrics count it.

**Moderator site.** `/v1/admin/...` is for the web site in `admin/` only (staff role + second
factor); the apps never call it.

## People in a city and invites — signed in, active members (ticket 14)

**Opt-in.** `PUT /v1/me/people` `{visible, city_id?, from?, until?}` — off by default. `city_id`
defaults to the stored People city, then the home city, and must be a browsable city when
`visible` is true. `from` / `until` are local days (`yyyy-MM-dd`) or `null`; `until` can't be in
the past or before `from`; `from` at most a year ahead. Any other key (e.g. coordinates) is
`400 VALIDATION`. Answers the updated `GET /v1/me`, which now has
`people: {visible, city_id, from, until}` and `profile.skill_levels`.

**Skill levels.** `PATCH /v1/me/profile` also takes `skill_levels: {<sport_id>: "beginner" |
"intermediate" | "advanced" | null}`; levels apply to the profile's sports after the rest of the
patch, `null` clears one. `GET /v1/profiles/:id` returns `skill_levels` (sport → level, sports
without a level are missing).

**List.** `GET /v1/cities/:id/people?cursor=&sport_id=&level=&when=now|soon` — 20 per page,
newest listing first, `next_cursor` while more exist. Only opted-in, active members with an
approved photo, not the caller, not blocked in either direction, whose `until` hasn't passed.
`when=now`: `from` empty or today or earlier; `when=soon`: `from` within the next 30 days; no
`when`: both. `level` alone matches any sport with that level; with `sport_id` it's that sport's
level. Item: `{id, first_name, photo_id|null, sports: [{id, level?}], here_from|null,
here_until|null, about}` (`about` cut to 140 characters). Never a location below the city.
`401` for guests, `403 PROFILE_INCOMPLETE` before onboarding, `404` for a city not open for
browsing, `429 RATE_LIMITED` after 60 requests in 5 minutes. Photos load through
`GET /v1/photos/:id?size=thumb` as usual.

**Invite.** `POST /v1/events/:id/invites` `{user_id}` — the host of an upcoming published event
invites a member who is in People. One invite per event and member (a repeat changes nothing);
`404` if the event isn't the caller's upcoming published event or the member isn't listed (or is
blocked); `409 ALREADY_MEMBER` if they are accepted, pending or waitlisted; `429 RATE_LIMITED`
after 20 a day. The invitee gets an inbox item and push of type `event_invite` that opens the
event (push body key `push.event_invite`).

**Analytics.** `people_list_viewed` (with `city_id`) when the People list is shown, and
`people_profile_opened` (with `city_id`) when a profile is opened from it.
