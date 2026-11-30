-- Ticket 24 private chats: next to the event chat, the host and each accepted member can write to
-- each other privately. A private message carries the member's id (thread_member_id); only that
-- member and the host see it. Same access, writing and retention rules as the event chat.
-- unread counts: chat_unread is now everything unread in the event (event chat + private chats),
-- which keeps the inbox item and push checks right; the chat list counts each chat on its own.

alter table public.messages
  add column thread_member_id uuid references public.profiles (id) on delete cascade;
create index messages_event_thread on public.messages (event_id, thread_member_id, sequence)
  where thread_member_id is not null;

-- Read position per private chat and reader (the event chat keeps chat_reads).
create table public.chat_thread_reads (
  event_id uuid not null references public.events (id) on delete cascade,
  member_id uuid not null references public.profiles (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  last_read_sequence bigint not null default 0,
  primary key (event_id, member_id, user_id)
);
alter table public.chat_thread_reads enable row level security;
revoke all on public.chat_thread_reads from public, anon, authenticated;

-- The host or the member of a private chat.
create function public.thread_party(p_event_id uuid, p_member uuid, uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select uid = p_member or exists (select 1 from public.events e where e.id = p_event_id and e.host_id = uid)
$$;

-- Private messages are visible to their two people only.
create or replace function public.message_visible(m public.messages, uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (m.author_id is null or not exists (
      select 1 from public.blocks b where b.blocker_id = uid and b.blocked_id = m.author_id))
    and not exists (select 1 from public.message_hides h where h.user_id = uid and h.message_id = m.id)
    and (m.thread_member_id is null or public.thread_party(m.event_id, m.thread_member_id, uid))
$$;

create function public.chat_group_unread(p_event_id uuid, uid uuid, p_after bigint)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.messages m
  where m.event_id = p_event_id and m.thread_member_id is null and m.sequence > coalesce(p_after, 0)
    and m.removed_at is null and m.author_id is distinct from uid and public.message_visible(m, uid)
$$;

-- Unread in one private chat, or in all of the caller's private chats of the event (p_member null).
create function public.chat_thread_unread(p_event_id uuid, p_member uuid, uid uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.messages m
  left join public.chat_thread_reads r
    on r.event_id = m.event_id and r.member_id = m.thread_member_id and r.user_id = uid
  where m.event_id = p_event_id and m.thread_member_id is not null
    and (p_member is null or m.thread_member_id = p_member)
    and m.sequence > coalesce(r.last_read_sequence, 0)
    and m.removed_at is null and m.author_id is distinct from uid and public.message_visible(m, uid)
$$;

create or replace function public.chat_unread(p_event_id uuid, uid uuid, p_after bigint)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select public.chat_group_unread(p_event_id, uid, p_after) + public.chat_thread_unread(p_event_id, null, uid)
$$;

-- The host may write to accepted members; a member only to the host. Null = not allowed.
create function public.thread_allowed(p_event_id uuid, p_member uuid, uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.events e
    join public.event_memberships m on m.event_id = e.id and m.user_id = p_member
    where e.id = p_event_id and m.status = 'accepted' and m.role = 'participant' and e.host_id <> p_member
      and (uid = e.host_id or uid = p_member)
      and not public.blocked_between(e.host_id, p_member))
$$;

-- GET /v1/me/chats — event chats, then private chats that have messages, most recent first.
-- A private chat card has thread_member_id and the other person (peer).
create or replace function public.api_me_chats()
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
    select jsonb_agg(c.card order by c.activity desc, c.id, c.thread nulls first)
    from (
      select e.id, t.member_id thread, coalesce(last.created_at, e.published_at, e.created_at) activity,
        jsonb_build_object(
          'event_id', e.id, 'title', e.title, 'sport_id', e.sport_id, 'city_id', e.city_id,
          'start_at', e.start_at, 'end_at', e.end_at, 'timezone', e.timezone,
          'phase', public.event_phase(e), 'role', m.role,
          'read_only', not public.chat_writable(e),
          'available_until', coalesce(e.cancelled_at, e.end_at) + interval '30 days',
          'last_activity_at', coalesce(last.created_at, e.published_at, e.created_at),
          'last_sequence', coalesce(last.sequence, 0),
          'last_read_sequence', coalesce(case when t.member_id is null then r.last_read_sequence else tr.last_read_sequence end, 0),
          'unread_count', case when t.member_id is null then public.chat_group_unread(e.id, uid, r.last_read_sequence)
            else public.chat_thread_unread(e.id, t.member_id, uid) end,
          'muted', coalesce(r.muted, false),
          'thread_member_id', t.member_id,
          'peer', case when t.member_id is not null then (
            select jsonb_build_object('id', p.id, 'display_name', p.display_name, 'photo_id', public.member_avatar(p.id))
            from public.profiles p where p.id = case when uid = e.host_id then t.member_id else e.host_id end) end) card
      from public.event_memberships m
      join public.events e on e.id = m.event_id
      cross join lateral (
        select null::uuid member_id
        union all
        select distinct x.thread_member_id from public.messages x
        where x.event_id = e.id and x.thread_member_id is not null
          and (x.thread_member_id = uid or e.host_id = uid)
          and public.thread_allowed(e.id, x.thread_member_id, uid)) t
      left join public.chat_reads r on r.event_id = e.id and r.user_id = uid
      left join public.chat_thread_reads tr on tr.event_id = e.id and tr.member_id = t.member_id and tr.user_id = uid
      left join lateral (
        select x.created_at, x.sequence from public.messages x
        where x.event_id = e.id and x.thread_member_id is not distinct from t.member_id and public.message_visible(x, uid)
        order by x.sequence desc limit 1) last on true
      where m.user_id = uid and m.status = 'accepted' and public.actor_can_read_event_private(e.id, uid)
        and (t.member_id is null or last.sequence is not null)) c),
    '[]'::jsonb));
end;
$$;

-- GET /v1/events/:id/messages?before=|after=|member= — member picks a private chat.
drop function public.api_event_messages(uuid, bigint, bigint, integer);
create function public.api_event_messages(p_event_id uuid, p_before bigint default null, p_after bigint default null,
  p_limit integer default 30, p_member uuid default null)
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
  if not public.actor_can_read_event_private(p_event_id, uid)
      or (p_member is not null and not public.thread_allowed(p_event_id, p_member, uid)) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  if p_after is not null then
    select jsonb_agg(public.message_json(page, uid) order by page.sequence), count(*), max(page.sequence)
    into items, n, edge
    from (select m.* from public.messages m
      where m.event_id = p_event_id and m.thread_member_id is not distinct from p_member
        and m.sequence > p_after and public.message_visible(m, uid)
      order by m.sequence limit page_size) page;
  else
    select jsonb_agg(public.message_json(page, uid) order by page.sequence), count(*), min(page.sequence)
    into items, n, edge
    from (select m.* from public.messages m
      where m.event_id = p_event_id and m.thread_member_id is not distinct from p_member
        and (p_before is null or m.sequence < p_before) and public.message_visible(m, uid)
      order by m.sequence desc limit page_size) page;
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'data', coalesce(items, '[]'::jsonb),
    'next_cursor', case when n = page_size then edge::text end));
end;
$$;

-- Sends to the event chat, or privately when p_member is given.
drop function public.api_event_message_send(uuid, text, uuid);
create function public.api_event_message_send(p_event_id uuid, p_text text, p_client_id uuid, p_member uuid default null)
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
  if not public.actor_can_read_event_private(p_event_id, uid)
      or (p_member is not null and not public.thread_allowed(p_event_id, p_member, uid)) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  if p_client_id is null then
    return public.api_error(400, 'VALIDATION', 'client_message_id must be a UUID', '{"client_message_id": "required"}');
  end if;
  select * into msg from public.messages where author_id = uid and client_message_id = p_client_id;
  if msg.id is not null then
    if msg.event_id <> p_event_id or msg.thread_member_id is distinct from p_member then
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
  perform pg_advisory_xact_lock(hashtextextended('chat:' || p_event_id::text, 0));
  insert into public.messages (event_id, author_id, kind, body, client_message_id, thread_member_id)
  values (p_event_id, uid, 'user', p_text, p_client_id, p_member)
  on conflict (author_id, client_message_id) do nothing
  returning * into msg;
  if msg.id is null then
    select * into msg from public.messages where author_id = uid and client_message_id = p_client_id;
    if msg.event_id <> p_event_id or msg.thread_member_id is distinct from p_member then
      return public.api_error(409, 'CONFLICT', 'client_message_id already used', '{"client_message_id": "used"}');
    end if;
  end if;
  -- Sending reads everything up to the own message.
  if p_member is null then
    insert into public.chat_reads (event_id, user_id, last_read_sequence) values (p_event_id, uid, msg.sequence)
    on conflict (event_id, user_id) do update
    set last_read_sequence = greatest(public.chat_reads.last_read_sequence, excluded.last_read_sequence);
  else
    insert into public.chat_thread_reads (event_id, member_id, user_id, last_read_sequence)
    values (p_event_id, p_member, uid, msg.sequence)
    on conflict (event_id, member_id, user_id) do update
    set last_read_sequence = greatest(public.chat_thread_reads.last_read_sequence, excluded.last_read_sequence);
  end if;
  return jsonb_build_object('data', public.message_json(msg, uid));
end;
$$;

-- PATCH /v1/events/:id/chat-read {last_read_sequence, member_id?}
drop function public.api_chat_read(uuid, bigint);
create function public.api_chat_read(p_event_id uuid, p_sequence bigint, p_member uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  latest bigint;
  pos bigint;
  unread integer;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_can_read_event_private(p_event_id, uid)
      or (p_member is not null and not public.thread_allowed(p_event_id, p_member, uid)) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  if p_sequence is null or p_sequence < 0 then
    return public.api_error(400, 'VALIDATION', 'Invalid last_read_sequence', '{"last_read_sequence": "invalid"}');
  end if;
  select coalesce(max(sequence), 0) into latest from public.messages
  where event_id = p_event_id and thread_member_id is not distinct from p_member;
  if p_member is null then
    insert into public.chat_reads (event_id, user_id, last_read_sequence)
    values (p_event_id, uid, least(p_sequence, latest))
    on conflict (event_id, user_id) do update
    set last_read_sequence = greatest(public.chat_reads.last_read_sequence, excluded.last_read_sequence)
    returning last_read_sequence into pos;
    unread := public.chat_group_unread(p_event_id, uid, pos);
  else
    insert into public.chat_thread_reads (event_id, member_id, user_id, last_read_sequence)
    values (p_event_id, p_member, uid, least(p_sequence, latest))
    on conflict (event_id, member_id, user_id) do update
    set last_read_sequence = greatest(public.chat_thread_reads.last_read_sequence, excluded.last_read_sequence)
    returning last_read_sequence into pos;
    unread := public.chat_thread_unread(p_event_id, p_member, uid);
    -- Nothing unread anywhere in the event: the inbox item is done too.
    if public.chat_unread(p_event_id, uid, (select last_read_sequence from public.chat_reads
        where event_id = p_event_id and user_id = uid)) = 0 then
      update public.notifications set read_at = now()
      where owner_id = uid and event_id = p_event_id and type = 'chat_activity' and read_at is null;
    end if;
  end if;
  return jsonb_build_object('data', jsonb_strip_nulls(jsonb_build_object(
    'event_id', p_event_id, 'member_id', p_member, 'last_read_sequence', pos, 'unread_count', unread)));
end;
$$;

-- A private message notifies only the other person.
create or replace function public.chat_notify()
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
      and (new.thread_member_id is null or public.thread_party(new.event_id, new.thread_member_id, m.user_id))
      and not coalesce(cr.muted, false) and not public.blocked_between(m.user_id, new.author_id)
  loop
    update public.notifications set created_at = now(), read_at = null
    where owner_id = r and event_id = new.event_id and type = 'chat_activity';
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

-- Hiding works only on messages the caller can see.
create or replace function public.api_message_hide(p_message_id uuid)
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
  select * into msg from public.messages where id = p_message_id and kind = 'user';
  if msg.id is null or not public.actor_can_read_event_private(msg.event_id, uid)
      or (msg.thread_member_id is not null and not public.thread_party(msg.event_id, msg.thread_member_id, uid)) then
    return public.api_error(404, 'NOT_FOUND', 'Message not found');
  end if;
  insert into public.message_hides (user_id, message_id) values (uid, msg.id) on conflict do nothing;
  return jsonb_build_object('data', jsonb_build_object('id', msg.id, 'hidden', true));
end;
$$;

-- Realtime: private rows reach their two people only; thread_member_id tells the app which chat.
create function public.chat_row_visible(p_event_id uuid, p_author uuid, p_member uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.chat_row_visible(p_event_id, p_author)
    and (p_member is null or public.thread_party(p_event_id, p_member, auth.uid()))
$$;
drop policy messages_realtime on public.messages;
create policy messages_realtime on public.messages for select to authenticated
using (public.chat_row_visible(event_id, author_id, thread_member_id));
grant select (thread_member_id) on public.messages to authenticated;

revoke execute on function public.thread_party(uuid, uuid, uuid), public.chat_group_unread(uuid, uuid, bigint),
  public.chat_thread_unread(uuid, uuid, uuid), public.thread_allowed(uuid, uuid, uuid),
  public.api_event_messages(uuid, bigint, bigint, integer, uuid),
  public.api_event_message_send(uuid, text, uuid, uuid), public.api_chat_read(uuid, bigint, uuid),
  public.chat_row_visible(uuid, uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.chat_row_visible(uuid, uuid, uuid) to authenticated;
grant execute on function public.api_event_messages(uuid, bigint, bigint, integer, uuid),
  public.api_event_message_send(uuid, text, uuid, uuid), public.api_chat_read(uuid, bigint, uuid)
  to authenticated;
