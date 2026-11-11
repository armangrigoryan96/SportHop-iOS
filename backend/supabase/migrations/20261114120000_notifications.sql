-- SC-09 notifications: inbox API, push settings, device registration, chat activity, reminders and
-- the checks the worker runs right before a push goes out.
--
-- The inbox row is the durable record; push is best-effort on top of it. Every push job is an
-- outbox row (kind `push` for things that already happened, `reminder` for scheduled ones), so a
-- retried command or worker run never adds a second inbox item or job. Settings switch pushes off,
-- never the inbox.

-- Dead-letter after five attempts (was eight); failed rows stay for an operator to review.
create or replace function public.outbox_max_attempts()
returns integer
language sql
immutable
set search_path = ''
as $$
  select 5
$$;

-- Lookups of a member's pending jobs for one event (chat aggregation, dropping reminders).
create index outbox_pending_target on public.outbox (kind, (payload ->> 'event_id'), (payload ->> 'user_id'))
  where state = 'pending';

-- Reminder inbox items are written by the worker; the key makes a retried delivery a no-op.
alter table public.notifications add column dedupe_key text unique check (char_length(dedupe_key) <= 200);
create index notifications_unread on public.notifications (owner_id) where read_at is null;

-- No row means everything on.
create table public.notification_settings (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  event_updates boolean not null default true,
  reminders boolean not null default true,
  chat_messages boolean not null default true,
  updated_at timestamptz not null default now()
);
alter table public.notification_settings enable row level security;
revoke all on public.notification_settings from public, anon, authenticated;

create function public.notification_category(p_type text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when p_type = 'chat_activity' then 'chat_messages'
    when p_type like 'reminder_%' then 'reminders' else 'event_updates' end
$$;

create function public.notification_settings_json(uid uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object('event_updates', coalesce(s.event_updates, true),
    'reminders', coalesce(s.reminders, true), 'chat_messages', coalesce(s.chat_messages, true))
  from (select 1) one left join public.notification_settings s on s.user_id = uid
$$;

create function public.notification_push_enabled(uid uuid, p_type text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((public.notification_settings_json(uid) ->> public.notification_category(p_type))::boolean, true)
$$;

-- The version lets the worker skip an update push when a newer one is already queued.
create or replace function public.event_notify(p_event_id uuid, p_type text, p_key text, recipients uuid[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r uuid;
  v integer := (select version from public.events where id = p_event_id);
begin
  foreach r in array coalesce(recipients, '{}') loop
    if public.outbox_enqueue(p_key || ':' || r, 'push',
        jsonb_build_object('user_id', r, 'event_id', p_event_id, 'type', p_type, 'version', v)) is not null then
      insert into public.notifications (owner_id, event_id, type) values (r, p_event_id, p_type);
    end if;
  end loop;
end;
$$;

-- Inbox item. The event part follows what the owner may still see; a hidden event shows no details.
create function public.notification_json(n public.notifications, uid uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object('id', n.id, 'type', n.type, 'created_at', n.created_at, 'read_at', n.read_at,
    'event', (select jsonb_build_object('id', e.id, 'title', e.title, 'sport_id', e.sport_id,
        'start_at', e.start_at, 'end_at', e.end_at, 'timezone', e.timezone, 'status', e.status)
      from public.events e
      where e.id = n.event_id and (e.host_id = uid or (e.status <> 'draft' and e.moderation_visibility = 'visible'))))
$$;

create function public.notification_unread_count(uid uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.notifications where owner_id = uid and read_at is null
$$;

-- GET /v1/me/notifications?cursor= — newest first, 20 per page, plus the unread count.
create function public.api_me_notifications(p_cursor text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  page_size constant integer := 20;
  cursor_at timestamptz;
  cursor_id uuid;
  rows_json jsonb;
  match_count integer;
  last_at timestamptz;
  last_id uuid;
  result jsonb;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if nullif(p_cursor, '') is not null then
    begin
      cursor_at := to_timestamp(split_part(convert_from(decode(p_cursor, 'base64'), 'UTF8'), '/', 1)::numeric / 1000000);
      cursor_id := split_part(convert_from(decode(p_cursor, 'base64'), 'UTF8'), '/', 2)::uuid;
    exception when others then
      return public.api_error(400, 'VALIDATION', 'Invalid cursor', '{"cursor": "invalid"}');
    end;
  end if;

  with picked as (
    select n, row_number() over (order by n.created_at desc, n.id desc) k
    from public.notifications n
    where n.owner_id = uid and (cursor_id is null or (n.created_at, n.id) < (cursor_at, cursor_id))
    order by n.created_at desc, n.id desc
    limit page_size + 1
  )
  select jsonb_agg(public.notification_json(p.n, uid) order by p.k) filter (where p.k <= page_size),
    count(*), max((p.n).created_at) filter (where p.k = page_size),
    (array_agg((p.n).id) filter (where p.k = page_size))[1]
  into rows_json, match_count, last_at, last_id
  from picked p;

  result := jsonb_build_object('data', coalesce(rows_json, '[]'), 'unread_count', public.notification_unread_count(uid));
  if match_count > page_size then
    result := result || jsonb_build_object('next_cursor', encode(convert_to(
      (extract(epoch from last_at) * 1000000)::bigint::text || '/' || last_id::text, 'UTF8'), 'base64'));
  end if;
  return result;
end;
$$;

-- PATCH /v1/me/notifications/read {ids?} — the given items, or all of them when ids is missing.
-- Already-read items keep their first read time.
create function public.api_me_notifications_read(p_ids uuid[])
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if p_ids is not null and cardinality(p_ids) > 100 then
    return public.api_error(400, 'VALIDATION', 'At most 100 ids', '{"ids": "too_many"}');
  end if;
  update public.notifications set read_at = now()
  where owner_id = uid and read_at is null and (p_ids is null or id = any (p_ids));
  return jsonb_build_object('data', jsonb_build_object('unread_count', public.notification_unread_count(uid)));
end;
$$;

-- GET / PATCH /v1/me/notification-settings {event_updates?, reminders?, chat_messages?}
create function public.api_me_notification_settings()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  return jsonb_build_object('data', public.notification_settings_json(uid));
end;
$$;

create function public.api_me_update_notification_settings(payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  k text;
  current jsonb;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  for k in select jsonb_object_keys(payload) loop
    if k not in ('event_updates', 'reminders', 'chat_messages') or jsonb_typeof(payload -> k) <> 'boolean' then
      return public.api_error(400, 'VALIDATION', 'Unknown or invalid setting', jsonb_build_object(k, 'invalid'));
    end if;
  end loop;
  current := public.notification_settings_json(uid) || payload;
  insert into public.notification_settings (user_id, event_updates, reminders, chat_messages)
  values (uid, (current ->> 'event_updates')::boolean, (current ->> 'reminders')::boolean,
    (current ->> 'chat_messages')::boolean)
  on conflict (user_id) do update set event_updates = excluded.event_updates, reminders = excluded.reminders,
    chat_messages = excluded.chat_messages, updated_at = now();
  return jsonb_build_object('data', public.notification_settings_json(uid));
end;
$$;

-- POST /v1/me/devices {installation_id, platform, token}. One row per app installation; signing in
-- on the same phone with another account moves the row. A token seen on another installation (app
-- reinstalled, token rotated) is dropped there, so one device never gets a push twice.
create function public.api_me_register_device(p_installation_id text, p_platform text, p_token text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  v_token text := btrim(p_token);
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if p_installation_id is null or p_installation_id !~ '^[0-9A-Za-z-]{8,64}$' then
    return public.api_error(400, 'VALIDATION', 'Invalid installation_id', '{"installation_id": "invalid"}');
  end if;
  if p_platform is null or p_platform not in ('ios', 'android') then
    return public.api_error(400, 'VALIDATION', 'Unknown platform', '{"platform": "invalid"}');
  end if;
  if v_token is null or v_token = '' or char_length(v_token) > 4096 then
    return public.api_error(400, 'VALIDATION', 'Invalid token', '{"token": "invalid"}');
  end if;
  delete from public.device_tokens d where d.token = v_token and d.installation_id <> p_installation_id;
  insert into public.device_tokens (installation_id, owner_id, platform, token)
  values (p_installation_id, uid, p_platform, v_token)
  on conflict (installation_id) do update set owner_id = excluded.owner_id, platform = excluded.platform,
    token = excluded.token, updated_at = now();
  return jsonb_build_object('data', jsonb_build_object('installation_id', p_installation_id));
end;
$$;

-- Chat activity: one unread inbox item per member and event (bumped by new messages) and at most
-- one push per minute, sent a minute after the first unpushed message. No text goes anywhere.
-- Muted chats and blocked authors produce nothing.
create function public.chat_notify()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  r uuid;
begin
  if new.kind <> 'user' then return null; end if;
  for r in
    select m.user_id from public.event_memberships m
    left join public.chat_reads cr on cr.event_id = m.event_id and cr.user_id = m.user_id
    where m.event_id = new.event_id and m.status = 'accepted' and m.user_id <> new.author_id
      and not coalesce(cr.muted, false) and not public.blocked_between(m.user_id, new.author_id)
  loop
    update public.notifications set created_at = now()
    where owner_id = r and event_id = new.event_id and type = 'chat_activity' and read_at is null;
    if not found then
      insert into public.notifications (owner_id, event_id, type) values (r, new.event_id, 'chat_activity');
    end if;
    if not exists (
        select 1 from public.outbox o
        where o.state = 'pending' and o.kind = 'push' and o.payload ->> 'event_id' = new.event_id::text
          and o.payload ->> 'user_id' = r::text and o.payload ->> 'type' = 'chat_activity') then
      perform public.outbox_enqueue('chat_activity:' || new.id || ':' || r, 'push',
        jsonb_build_object('user_id', r, 'event_id', new.event_id, 'type', 'chat_activity'),
        now() + interval '60 seconds');
    end if;
  end loop;
  return null;
end;
$$;
create trigger messages_notify after insert on public.messages
for each row execute function public.chat_notify();

-- Reading up to the latest message clears the chat item in the inbox.
create function public.chat_read_clears_inbox()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if public.chat_unread(new.event_id, new.user_id, new.last_read_sequence) = 0 then
    update public.notifications set read_at = now()
    where owner_id = new.user_id and event_id = new.event_id and type = 'chat_activity' and read_at is null;
  end if;
  return null;
end;
$$;
create trigger chat_reads_clear_inbox after update of last_read_sequence on public.chat_reads
for each row when (new.last_read_sequence > old.last_read_sequence)
execute function public.chat_read_clears_inbox();

-- Reminders 24 h and 2 h before the start, for accepted members (the host included). A slot that is
-- already past is skipped, so a late join gets no missed reminder. The start time is part of the
-- key, so a rescheduled event gets fresh jobs; the old ones are deleted below and, if one slips
-- through, the worker skips it because the start no longer matches.
create function public.reminders_schedule(e public.events, p_user uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  slot record;
begin
  for slot in select * from (values ('24h', interval '24 hours'), ('2h', interval '2 hours')) s (name, ahead) loop
    if e.start_at - slot.ahead > now() then
      perform public.outbox_enqueue(
        'reminder:' || e.id || ':' || p_user || ':' || public.ms_epoch(e.start_at) || ':' || slot.name, 'reminder',
        jsonb_build_object('user_id', p_user, 'event_id', e.id, 'slot', slot.name, 'start', public.ms_epoch(e.start_at)),
        e.start_at - slot.ahead);
    end if;
  end loop;
end;
$$;

create function public.reminders_drop(p_event_id uuid, p_user uuid default null)
returns void
language sql
security definer
set search_path = ''
as $$
  delete from public.outbox
  where state = 'pending' and kind = 'reminder' and payload ->> 'event_id' = p_event_id::text
    and (p_user is null or payload ->> 'user_id' = p_user::text)
$$;

create function public.membership_reminders()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  e public.events;
begin
  if new.status = 'accepted' and (tg_op = 'INSERT' or old.status <> 'accepted') then
    select * into e from public.events where id = new.event_id;
    if e.status = 'published' and e.moderation_visibility = 'visible' then
      perform public.reminders_schedule(e, new.user_id);
    end if;
  elsif tg_op = 'UPDATE' and old.status = 'accepted' and new.status <> 'accepted' then
    perform public.reminders_drop(new.event_id, new.user_id);
  end if;
  return null;
end;
$$;
create trigger memberships_reminders after insert or update of status on public.event_memberships
for each row execute function public.membership_reminders();

create function public.event_reminders()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  was_active boolean := old.status = 'published' and old.moderation_visibility = 'visible';
  is_active boolean := new.status = 'published' and new.moderation_visibility = 'visible';
  moved boolean := new.start_at is distinct from old.start_at;
  r uuid;
begin
  if was_active and (not is_active or moved) then
    perform public.reminders_drop(new.id);
  end if;
  if is_active and (not was_active or moved) then
    for r in select user_id from public.event_memberships where event_id = new.id and status = 'accepted' loop
      perform public.reminders_schedule(new, r);
    end loop;
  end if;
  return null;
end;
$$;
create trigger events_reminders after update on public.events
for each row execute function public.event_reminders();

-- Worker, right before a push: is it still wanted, and where does it go? Rechecks the account,
-- event state and version, membership, mute and settings. A reminder's inbox item is written here,
-- once. Returns {deliver: false, reason} or {deliver: true, type, event_id, title, tokens}.
create function public.push_prepare(p_outbox_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  o public.outbox;
  uid uuid;
  e public.events;
  m public.event_memberships;
  cr public.chat_reads;
  t text;
begin
  select * into o from public.outbox where id = p_outbox_id;
  if o.id is null then return '{"deliver": false, "reason": "missing"}'; end if;
  uid := (o.payload ->> 'user_id')::uuid;
  select * into e from public.events where id = (o.payload ->> 'event_id')::uuid;
  select * into m from public.event_memberships where event_id = e.id and user_id = uid;
  if not public.actor_is_active(uid) or e.id is null
      or (e.moderation_visibility <> 'visible' and e.host_id <> uid) then
    return '{"deliver": false, "reason": "not_eligible"}';
  end if;

  if o.kind = 'reminder' then
    t := 'reminder_' || (o.payload ->> 'slot');
    if e.status <> 'published' or e.start_at <= now() or public.ms_epoch(e.start_at) <> o.payload ->> 'start'
        or m.status is distinct from 'accepted' then
      return '{"deliver": false, "reason": "not_eligible"}';
    end if;
    insert into public.notifications (owner_id, event_id, type, dedupe_key)
    values (uid, e.id, t, o.dedupe_key)
    on conflict (dedupe_key) do nothing;
  else
    t := o.payload ->> 'type';
    if t = 'chat_activity' then
      select * into cr from public.chat_reads where event_id = e.id and user_id = uid;
      if m.status is distinct from 'accepted' or coalesce(cr.muted, false)
          or public.chat_unread(e.id, uid, cr.last_read_sequence) = 0 then
        return '{"deliver": false, "reason": "not_eligible"}';
      end if;
    elsif t = 'event_updated' then
      if e.status <> 'published' or e.version > coalesce((o.payload ->> 'version')::integer, e.version)
          or m.status is null or m.status not in ('accepted', 'pending', 'waitlisted') then
        return '{"deliver": false, "reason": "not_eligible"}';
      end if;
    end if;
  end if;

  if not public.notification_push_enabled(uid, t) then
    return '{"deliver": false, "reason": "push_off"}';
  end if;
  return jsonb_build_object('deliver', true, 'type', t, 'event_id', e.id, 'title', e.title,
    'tokens', coalesce((select jsonb_agg(jsonb_build_object(
        'installation_id', d.installation_id, 'platform', d.platform, 'token', d.token) order by d.installation_id)
      from public.device_tokens d where d.owner_id = uid), '[]'));
end;
$$;

-- The push provider said this token is no longer valid. Only that exact token is removed, so a
-- token the app registered again in the meantime stays.
create function public.device_token_unregistered(p_installation_id text, p_token text)
returns void
language sql
security definer
set search_path = ''
as $$
  delete from public.device_tokens where installation_id = p_installation_id and token = p_token
$$;

revoke execute on function public.notification_category(text), public.notification_settings_json(uuid),
  public.notification_push_enabled(uuid, text), public.notification_json(public.notifications, uuid),
  public.notification_unread_count(uuid), public.api_me_notifications(text),
  public.api_me_notifications_read(uuid[]), public.api_me_notification_settings(),
  public.api_me_update_notification_settings(jsonb), public.api_me_register_device(text, text, text),
  public.chat_notify(), public.chat_read_clears_inbox(), public.reminders_schedule(public.events, uuid),
  public.reminders_drop(uuid, uuid), public.membership_reminders(), public.event_reminders(),
  public.push_prepare(uuid), public.device_token_unregistered(text, text)
  from public, anon, authenticated;
grant execute on function public.api_me_notifications(text), public.api_me_notifications_read(uuid[]),
  public.api_me_notification_settings(), public.api_me_update_notification_settings(jsonb),
  public.api_me_register_device(text, text, text)
  to authenticated;
grant execute on function public.push_prepare(uuid), public.device_token_unregistered(text, text) to service_role;
