-- Ticket 25: editing own messages and emoji reactions (one per member and message, like a quick
-- "like"). Both work in the event chat and in private chats, while the chat is writable.
-- An edit or a reaction touches messages.changed_at, so realtime sends an update and the apps
-- reload that message.

alter table public.messages
  add column edited_at timestamptz,
  add column changed_at timestamptz;

create table public.message_reactions (
  message_id uuid not null references public.messages (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  emoji text not null check (emoji in ('👍', '❤️', '😂', '😮', '😢', '🔥', '👏', '👎')),
  created_at timestamptz not null default now(),
  primary key (message_id, user_id)
);
alter table public.message_reactions enable row level security;
revoke all on public.message_reactions from public, anon, authenticated;

-- Same as 20261113120000_event_chat.sql plus `edited` and `reactions` [{emoji, count, mine}].
-- Reactions of members the caller blocked are left out.
create or replace function public.message_json(m public.messages, uid uuid)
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
    'client_message_id', case when m.author_id = uid then m.client_message_id end,
    'edited', m.edited_at is not null and m.removed_at is null,
    'reactions', case when m.removed_at is not null then '[]'::jsonb else coalesce((
      select jsonb_agg(jsonb_build_object('emoji', x.emoji, 'count', x.n, 'mine', x.mine) order by x.first)
      from (select r.emoji, count(*) n, bool_or(r.user_id = uid) mine, min(r.created_at) first
        from public.message_reactions r
        where r.message_id = m.id and not exists (
          select 1 from public.blocks b where b.blocker_id = uid and b.blocked_id = r.user_id)
        group by r.emoji) x), '[]'::jsonb) end)
  from (select 1) one
  left join public.profiles p on p.id = m.author_id
$$;

-- PATCH /v1/messages/:id {text} — own messages, while the chat is writable.
create function public.api_message_edit(p_message_id uuid, p_text text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  msg public.messages;
  e public.events;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  select * into msg from public.messages where id = p_message_id and author_id = uid and kind = 'user' for update;
  if msg.id is null or msg.removed_at is not null or not public.actor_can_read_event_private(msg.event_id, uid)
      or not public.message_visible(msg, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Message not found');
  end if;
  if p_text is null or btrim(p_text, E' \t\r\n') = '' or char_length(p_text) > 2000 then
    return public.api_error(400, 'VALIDATION', 'Message must be 1–2000 characters', '{"text": "length"}');
  end if;
  select * into e from public.events where id = msg.event_id;
  if not public.chat_writable(e) then
    return public.api_error(409, 'CHAT_READ_ONLY', 'This chat is read-only');
  end if;
  if msg.body is distinct from p_text then
    update public.messages set body = p_text, edited_at = now(), changed_at = now()
    where id = msg.id returning * into msg;
  end if;
  return jsonb_build_object('data', public.message_json(msg, uid));
end;
$$;

-- PUT /v1/messages/:id/reaction {emoji} — sets the caller's reaction; emoji null removes it.
create function public.api_message_react(p_message_id uuid, p_emoji text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  msg public.messages;
  e public.events;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  select * into msg from public.messages where id = p_message_id and kind = 'user';
  if msg.id is null or msg.removed_at is not null or not public.actor_can_read_event_private(msg.event_id, uid)
      or not public.message_visible(msg, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Message not found');
  end if;
  if p_emoji is not null and p_emoji not in ('👍', '❤️', '😂', '😮', '😢', '🔥', '👏', '👎') then
    return public.api_error(400, 'VALIDATION', 'Unknown reaction', '{"emoji": "invalid"}');
  end if;
  select * into e from public.events where id = msg.event_id;
  if not public.chat_writable(e) then
    return public.api_error(409, 'CHAT_READ_ONLY', 'This chat is read-only');
  end if;
  if p_emoji is null then
    delete from public.message_reactions where message_id = msg.id and user_id = uid;
  else
    insert into public.message_reactions (message_id, user_id, emoji) values (msg.id, uid, p_emoji)
    on conflict (message_id, user_id) do update set emoji = excluded.emoji, created_at = now()
    where public.message_reactions.emoji <> excluded.emoji;
  end if;
  update public.messages set changed_at = now() where id = msg.id returning * into msg;
  return jsonb_build_object('data', public.message_json(msg, uid));
end;
$$;

revoke execute on function public.api_message_edit(uuid, text), public.api_message_react(uuid, text)
  from public, anon, authenticated;
grant execute on function public.api_message_edit(uuid, text), public.api_message_react(uuid, text) to authenticated;
