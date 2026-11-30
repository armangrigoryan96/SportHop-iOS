-- Ticket 26: chat texts are stored encrypted. The `api` function encrypts each text with a key
-- only it holds (secret MESSAGE_KEY) and decrypts on the way out; the database sees the plain
-- text only as a function argument, to check length and the word filter, and stores `enc1:...`.
-- Texts written before this migration are encrypted by backend/scripts/encrypt-messages.ts.
-- p_body null keeps storing p_text: the database tests call the functions without the api.

-- Room for the ciphertext: 2000 characters of UTF-8 grow to about 11 000 in base64.
alter table public.messages drop constraint messages_body_check;
alter table public.messages add constraint messages_body_check check (char_length(body) between 1 and 12000);

-- The filter checks the plain text in the functions below; the stored column holds ciphertext.
drop trigger messages_text_filter on public.messages;

-- Refuses a text the word filter blocks (the same error as the trigger it replaces) and a stored
-- form that isn't shaped like one the api makes.
create function public.message_text_check(p_text text, p_body text)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.text_allowed(p_text) then
    raise exception using errcode = 'SH400', message = 'TEXT_NOT_ALLOWED', detail = 'text';
  end if;
  if p_body is not null and (char_length(p_body) > 12000 or p_body !~ '^enc1:[A-Za-z0-9+/]{40,}={0,2}$') then
    raise exception using errcode = 'SH400', message = 'TEXT_NOT_ALLOWED', detail = 'text';
  end if;
end;
$$;

-- Sends to the event chat, or privately when p_member is given.
drop function public.api_event_message_send(uuid, text, uuid, uuid);
create function public.api_event_message_send(p_event_id uuid, p_text text, p_client_id uuid, p_member uuid default null,
  p_body text default null)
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
  perform public.message_text_check(p_text, p_body);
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
  values (p_event_id, uid, 'user', coalesce(p_body, p_text), p_client_id, p_member)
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

-- PATCH /v1/messages/:id {text} — own messages, while the chat is writable.
drop function public.api_message_edit(uuid, text);
create function public.api_message_edit(p_message_id uuid, p_text text, p_body text default null)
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
  perform public.message_text_check(p_text, p_body);
  select * into e from public.events where id = msg.event_id;
  if not public.chat_writable(e) then
    return public.api_error(409, 'CHAT_READ_ONLY', 'This chat is read-only');
  end if;
  -- A ciphertext differs on every save, so the stored text can't tell an unchanged edit; the app
  -- doesn't send one.
  if p_body is not null or msg.body is distinct from p_text then
    update public.messages set body = coalesce(p_body, p_text), edited_at = now(), changed_at = now()
    where id = msg.id returning * into msg;
  end if;
  return jsonb_build_object('data', public.message_json(msg, uid));
end;
$$;

-- The admin site shortens the label itself: cutting here would cut the ciphertext.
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
      when 'message' then r.evidence ->> 'body'
      else 'Photo' end,
    'reporter', jsonb_build_object('id', r.reporter_id,
      'display_name', (select display_name from public.profiles where id = r.reporter_id)),
    'open_reports_on_target', (select count(*) from public.reports x
      where x.target_type = r.target_type and x.target_id = r.target_id and x.state <> 'closed'))
$$;

revoke execute on function public.message_text_check(text, text),
  public.api_event_message_send(uuid, text, uuid, uuid, text), public.api_message_edit(uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.api_event_message_send(uuid, text, uuid, uuid, text),
  public.api_message_edit(uuid, text, text) to authenticated;
