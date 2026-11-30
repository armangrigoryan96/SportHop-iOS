-- Reverts 20261129120000_private_chats.sql: no private chats. Private messages are deleted.
-- Revert 20261130120000_message_edit_reactions.sql first.

drop policy messages_realtime on public.messages;
create policy messages_realtime on public.messages for select to authenticated
using (public.chat_row_visible(event_id, author_id));
drop function public.chat_row_visible(uuid, uuid, uuid);
revoke select (thread_member_id) on public.messages from authenticated;

delete from public.messages where thread_member_id is not null;

drop function public.api_event_messages(uuid, bigint, bigint, integer, uuid);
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


drop function public.api_event_message_send(uuid, text, uuid, uuid);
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


drop function public.api_chat_read(uuid, bigint, uuid);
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


create or replace function public.chat_unread(p_event_id uuid, uid uuid, p_after bigint)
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
$$;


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
  if msg.id is null or not public.actor_can_read_event_private(msg.event_id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Message not found');
  end if;
  insert into public.message_hides (user_id, message_id) values (uid, msg.id) on conflict do nothing;
  return jsonb_build_object('data', jsonb_build_object('id', msg.id, 'hidden', true));
end;
$$;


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


drop function public.thread_allowed(uuid, uuid, uuid);
drop function public.chat_thread_unread(uuid, uuid, uuid);
drop function public.chat_group_unread(uuid, uuid, bigint);
drop function public.thread_party(uuid, uuid, uuid);
drop table public.chat_thread_reads;
drop index public.messages_event_thread;
alter table public.messages drop column thread_member_id;

revoke execute on function public.api_event_messages(uuid, bigint, bigint, integer),
  public.api_event_message_send(uuid, text, uuid), public.api_chat_read(uuid, bigint)
  from public, anon, authenticated;
grant execute on function public.api_event_messages(uuid, bigint, bigint, integer),
  public.api_event_message_send(uuid, text, uuid), public.api_chat_read(uuid, bigint)
  to authenticated;
