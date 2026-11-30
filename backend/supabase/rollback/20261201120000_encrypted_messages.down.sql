-- Reverts 20261201120000_encrypted_messages.sql. Stored texts stay encrypted: run
-- backend/scripts/encrypt-messages.ts --decrypt first if they must become readable again.

drop function public.api_event_message_send(uuid, text, uuid, uuid, text);
drop function public.api_message_edit(uuid, text, text);
drop function public.message_text_check(text, text);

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

create or replace function public.admin_report_row(r public.reports)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select public.report_json(r) || jsonb_build_object(
    'urgent', r.reason in ('harassment', 'inappropriate_content'),
    'explanation', r.explanation,
    'label', case r.target_type
      when 'user' then r.evidence ->> 'display_name'
      when 'event' then r.evidence ->> 'title'
      when 'message' then left(r.evidence ->> 'body', 80)
      else 'Photo' end,
    'reporter', jsonb_build_object('id', r.reporter_id,
      'display_name', (select display_name from public.profiles where id = r.reporter_id)),
    'open_reports_on_target', (select count(*) from public.reports x
      where x.target_type = r.target_type and x.target_id = r.target_id and x.state <> 'closed'))
$$;

create trigger messages_text_filter before insert or update on public.messages
  for each row when (new.kind = 'user') execute function public.text_filter_guard('body:text');
alter table public.messages drop constraint messages_body_check;
alter table public.messages add constraint messages_body_check check (char_length(body) between 1 and 2000) not valid;

revoke execute on function public.api_event_message_send(uuid, text, uuid, uuid), public.api_message_edit(uuid, text)
  from public, anon, authenticated;
grant execute on function public.api_event_message_send(uuid, text, uuid, uuid), public.api_message_edit(uuid, text)
  to authenticated;
