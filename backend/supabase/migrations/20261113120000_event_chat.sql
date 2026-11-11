-- SC-08 event chat. Host and accepted members only (actor_can_read_event_private): access ends at
-- once on removal, leaving or suspension, and 30 days after the event ended or was cancelled.
-- Writing stops when the event ends or is cancelled. Messages from one event are numbered in
-- commit order (one lock per event), so a client that fetches "after my last sequence" never
-- skips a message that was committed late.
--
-- Realtime: Postgres Changes on messages and the caller's own memberships, checked by the RLS
-- policies below for every change and every subscriber. Clients may select only content-free
-- columns, so a realtime payload is a signal; text is always read through the API.

create index messages_author_created on public.messages (author_id, created_at);

-- Event-level system messages carry a code in body; the apps translate it.
create function public.chat_writable(e public.events)
returns boolean
language sql
stable
set search_path = ''
as $$
  select e.status = 'published' and e.moderation_visibility = 'visible' and e.end_at > now()
$$;

create function public.chat_post(p_event_id uuid, p_author uuid, p_kind public.message_kind, p_body text, p_client_id uuid)
returns public.messages
language plpgsql
security definer
set search_path = ''
as $$
declare
  msg public.messages;
begin
  perform pg_advisory_xact_lock(hashtextextended('chat:' || p_event_id::text, 0));
  insert into public.messages (event_id, author_id, kind, body, client_message_id)
  values (p_event_id, p_author, p_kind, p_body, p_client_id)
  on conflict (author_id, client_message_id) do nothing
  returning * into msg;
  if msg.id is null then
    select * into msg from public.messages where author_id = p_author and client_message_id = p_client_id;
  end if;
  return msg;
end;
$$;

create function public.message_json(m public.messages, uid uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', m.id, 'event_id', m.event_id, 'sequence', m.sequence, 'kind', m.kind,
    'author', case when p.id is not null then jsonb_build_object(
      'id', p.id, 'display_name', p.display_name, 'photo_id', public.member_avatar(p.id)) end,
    'mine', m.author_id is not distinct from uid and m.kind = 'user',
    'body', m.body, 'removed', m.removed_at is not null, 'created_at', m.created_at,
    'client_message_id', case when m.author_id = uid then m.client_message_id end)
  from (select 1) one
  left join public.profiles p on p.id = m.author_id
$$;

-- Messages the caller sees: blocked authors are filtered out for the blocker.
create function public.message_visible(m public.messages, uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select m.author_id is null or not exists (
    select 1 from public.blocks b where b.blocker_id = uid and b.blocked_id = m.author_id)
$$;

create function public.chat_unread(p_event_id uuid, uid uuid, p_after bigint)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.messages m
  where m.event_id = p_event_id and m.sequence > coalesce(p_after, 0) and m.removed_at is null
    and m.author_id is distinct from uid and public.message_visible(m, uid)
$$;

-- GET /v1/me/chats — every conversation the caller can open, most recent activity first.
create function public.api_me_chats()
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
  if not public.actor_is_active(uid) then return jsonb_build_object('data', '[]'::jsonb); end if;
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(c.card order by c.activity desc, c.id)
    from (
      select e.id, coalesce(last.created_at, e.published_at, e.created_at) activity,
        jsonb_build_object(
          'event_id', e.id, 'title', e.title, 'sport_id', e.sport_id, 'city_id', e.city_id,
          'start_at', e.start_at, 'end_at', e.end_at, 'timezone', e.timezone,
          'phase', public.event_phase(e), 'role', m.role,
          'read_only', not public.chat_writable(e),
          'available_until', coalesce(e.cancelled_at, e.end_at) + interval '30 days',
          'last_activity_at', coalesce(last.created_at, e.published_at, e.created_at),
          'last_sequence', coalesce(last.sequence, 0),
          'last_read_sequence', coalesce(r.last_read_sequence, 0),
          'unread_count', public.chat_unread(e.id, uid, r.last_read_sequence),
          'muted', coalesce(r.muted, false)) card
      from public.event_memberships m
      join public.events e on e.id = m.event_id
      left join public.chat_reads r on r.event_id = e.id and r.user_id = uid
      left join lateral (
        select x.created_at, x.sequence from public.messages x
        where x.event_id = e.id and public.message_visible(x, uid)
        order by x.sequence desc limit 1) last on true
      where m.user_id = uid and m.status = 'accepted' and public.actor_can_read_event_private(e.id, uid)) c),
    '[]'::jsonb));
end;
$$;

-- GET /v1/events/:id/messages?before=|after= — chronological pages of up to 30 (max 100).
-- No cursor: the latest page. before: the page just older (next_cursor = its oldest sequence while
-- more exist). after: the next page newer, for catching up after a reconnect.
drop function public.api_event_messages(uuid, bigint, integer);
create function public.api_event_messages(p_event_id uuid, p_before bigint default null, p_after bigint default null, p_limit integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  page_size integer := least(greatest(coalesce(p_limit, 30), 1), 100);
  items jsonb;
  n integer;
  edge bigint;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Session missing or expired'); end if;
  if not public.actor_can_read_event_private(p_event_id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  if p_after is not null then
    select jsonb_agg(public.message_json(page, uid) order by page.sequence), count(*), max(page.sequence)
    into items, n, edge
    from (select m.* from public.messages m
      where m.event_id = p_event_id and m.sequence > p_after and public.message_visible(m, uid)
      order by m.sequence limit page_size) page;
  else
    select jsonb_agg(public.message_json(page, uid) order by page.sequence), count(*), min(page.sequence)
    into items, n, edge
    from (select m.* from public.messages m
      where m.event_id = p_event_id and (p_before is null or m.sequence < p_before) and public.message_visible(m, uid)
      order by m.sequence desc limit page_size) page;
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'data', coalesce(items, '[]'::jsonb),
    'next_cursor', case when n = page_size then edge::text end));
end;
$$;

-- POST /v1/events/:id/messages {text, client_message_id}. Membership is checked on every attempt,
-- so a retry after removal fails; a retry of a stored message returns it instead of a copy.
create function public.api_event_message_send(p_event_id uuid, p_text text, p_client_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  msg public.messages;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_can_read_event_private(p_event_id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  if p_client_id is null then
    return public.api_error(400, 'VALIDATION', 'client_message_id must be a UUID', '{"client_message_id": "required"}');
  end if;
  select * into msg from public.messages where author_id = uid and client_message_id = p_client_id;
  if msg.id is not null then
    if msg.event_id <> p_event_id then
      return public.api_error(409, 'CONFLICT', 'client_message_id already used', '{"client_message_id": "used"}');
    end if;
    return jsonb_build_object('data', public.message_json(msg, uid));
  end if;
  if p_text is null or btrim(p_text, E' \t\r\n') = '' or char_length(p_text) > 2000 then
    return public.api_error(400, 'VALIDATION', 'Message must be 1–2000 characters', '{"text": "length"}');
  end if;
  select * into e from public.events where id = p_event_id;
  if not public.chat_writable(e) then
    return public.api_error(409, 'CHAT_READ_ONLY', 'This chat is read-only');
  end if;
  if (select count(*) from public.messages
      where author_id = uid and kind = 'user' and created_at > now() - interval '1 minute') >= 20 then
    return public.api_error(429, 'RATE_LIMITED', 'Too many messages. Wait a minute');
  end if;
  msg := public.chat_post(p_event_id, uid, 'user', p_text, p_client_id);
  if msg.event_id <> p_event_id then
    return public.api_error(409, 'CONFLICT', 'client_message_id already used', '{"client_message_id": "used"}');
  end if;
  -- Sending reads everything up to the own message.
  insert into public.chat_reads (event_id, user_id, last_read_sequence) values (p_event_id, uid, msg.sequence)
  on conflict (event_id, user_id) do update
  set last_read_sequence = greatest(public.chat_reads.last_read_sequence, excluded.last_read_sequence);
  return jsonb_build_object('data', public.message_json(msg, uid));
end;
$$;

-- DELETE /v1/messages/:id — own messages only, while the chat is readable. Leaves a tombstone.
create function public.api_message_delete(p_message_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  msg public.messages;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  select * into msg from public.messages where id = p_message_id and author_id = uid and kind = 'user' for update;
  if msg.id is null or not public.actor_can_read_event_private(msg.event_id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Message not found');
  end if;
  if msg.removed_at is null then
    update public.messages set body = null, removed_at = now() where id = msg.id returning * into msg;
  end if;
  return jsonb_build_object('data', public.message_json(msg, uid));
end;
$$;

-- PATCH /v1/events/:id/chat-read {last_read_sequence} — only moves forward, never past the end.
create function public.api_chat_read(p_event_id uuid, p_sequence bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  r public.chat_reads;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_can_read_event_private(p_event_id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  if p_sequence is null or p_sequence < 0 then
    return public.api_error(400, 'VALIDATION', 'Invalid last_read_sequence', '{"last_read_sequence": "invalid"}');
  end if;
  insert into public.chat_reads (event_id, user_id, last_read_sequence)
  values (p_event_id, uid, least(p_sequence,
    coalesce((select max(sequence) from public.messages where event_id = p_event_id), 0)))
  on conflict (event_id, user_id) do update
  set last_read_sequence = greatest(public.chat_reads.last_read_sequence, excluded.last_read_sequence)
  returning * into r;
  return jsonb_build_object('data', jsonb_build_object(
    'event_id', p_event_id, 'last_read_sequence', r.last_read_sequence,
    'unread_count', public.chat_unread(p_event_id, uid, r.last_read_sequence)));
end;
$$;

-- PATCH /v1/events/:id/chat-mute {muted}
create function public.api_chat_mute(p_event_id uuid, p_muted boolean)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  r public.chat_reads;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_can_read_event_private(p_event_id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  if p_muted is null then
    return public.api_error(400, 'VALIDATION', 'muted must be true or false', '{"muted": "invalid"}');
  end if;
  insert into public.chat_reads (event_id, user_id, muted) values (p_event_id, uid, p_muted)
  on conflict (event_id, user_id) do update set muted = excluded.muted
  returning * into r;
  return jsonb_build_object('data', jsonb_build_object('event_id', p_event_id, 'muted', r.muted));
end;
$$;

-- System messages for changes members must not miss.
create function public.event_chat_updates()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.status <> 'published' then return new; end if;
  if new.status = 'cancelled' then
    perform public.chat_post(new.id, null, 'system', 'event_cancelled', null);
  elsif new.status = 'published' then
    if (new.start_at, new.end_at) is distinct from (old.start_at, old.end_at) then
      perform public.chat_post(new.id, null, 'system', 'event_time_changed', null);
    end if;
    if (new.venue_name, new.venue_address, new.location::text) is distinct from
       (old.venue_name, old.venue_address, old.location::text) then
      perform public.chat_post(new.id, null, 'system', 'event_venue_changed', null);
    end if;
  end if;
  return new;
end;
$$;
create trigger events_chat_updates after update on public.events
for each row execute function public.event_chat_updates();

-- Worker: chats close 30 days after the end or cancellation; reported messages stay as evidence.
create function public.purge_expired_chats()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  n integer;
begin
  delete from public.messages m
  using public.events e
  where e.id = m.event_id and e.status in ('published', 'completed', 'cancelled')
    and coalesce(e.cancelled_at, e.end_at) + interval '30 days' < now()
    and not exists (select 1 from public.reports r where r.target_type = 'message' and r.target_id = m.id);
  get diagnostics n = row_count;
  return n;
end;
$$;

-- Realtime. Content-free columns only; rows follow the same access rules as the API. The policy
-- helper reads the caller from the session, so it reveals nothing about other members.
create function public.chat_row_visible(p_event_id uuid, p_author uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.actor_can_read_event_private(p_event_id, auth.uid()) and (p_author is null or not exists (
    select 1 from public.blocks b where b.blocker_id = auth.uid() and b.blocked_id = p_author))
$$;

grant select (id, event_id, sequence, kind, created_at, removed_at) on public.messages to authenticated;
create policy messages_realtime on public.messages for select to authenticated
using (public.chat_row_visible(event_id, author_id));

grant select (id, event_id, user_id, status) on public.event_memberships to authenticated;
create policy memberships_own on public.event_memberships for select to authenticated
using (user_id = (select auth.uid()));

alter publication supabase_realtime add table public.messages, public.event_memberships;

revoke execute on function public.chat_writable(public.events),
  public.chat_post(uuid, uuid, public.message_kind, text, uuid), public.message_json(public.messages, uuid),
  public.message_visible(public.messages, uuid), public.chat_unread(uuid, uuid, bigint),
  public.api_me_chats(), public.api_event_messages(uuid, bigint, bigint, integer),
  public.api_event_message_send(uuid, text, uuid), public.api_message_delete(uuid),
  public.api_chat_read(uuid, bigint), public.api_chat_mute(uuid, boolean),
  public.event_chat_updates(), public.purge_expired_chats(), public.chat_row_visible(uuid, uuid)
  from public, anon, authenticated;
-- The realtime policy calls this as the subscriber.
grant execute on function public.chat_row_visible(uuid, uuid) to authenticated;
grant execute on function public.api_me_chats(), public.api_event_messages(uuid, bigint, bigint, integer),
  public.api_event_message_send(uuid, text, uuid), public.api_message_delete(uuid),
  public.api_chat_read(uuid, bigint), public.api_chat_mute(uuid, boolean)
  to authenticated;
grant execute on function public.purge_expired_chats() to service_role;
