-- Reverts 20261113120000_event_chat.sql. Afterwards re-run api_event_messages(uuid, bigint, integer)
-- and its grants from 20261106120100_access_functions.sql. Messages already sent stay.
alter publication supabase_realtime drop table public.messages, public.event_memberships;
drop policy if exists memberships_own on public.event_memberships;
drop policy if exists messages_realtime on public.messages;
revoke select on public.event_memberships, public.messages from authenticated;
drop trigger if exists events_chat_updates on public.events;
drop function if exists public.event_chat_updates();
drop function if exists public.purge_expired_chats();
drop function if exists public.chat_row_visible(uuid, uuid);
drop function if exists public.api_chat_mute(uuid, boolean);
drop function if exists public.api_chat_read(uuid, bigint);
drop function if exists public.api_message_delete(uuid);
drop function if exists public.api_event_message_send(uuid, text, uuid);
drop function if exists public.api_event_messages(uuid, bigint, bigint, integer);
drop function if exists public.api_me_chats();
drop function if exists public.chat_unread(uuid, uuid, bigint);
drop function if exists public.message_visible(public.messages, uuid);
drop function if exists public.message_json(public.messages, uuid);
drop function if exists public.chat_post(uuid, uuid, public.message_kind, text, uuid);
drop function if exists public.chat_writable(public.events);
drop index if exists public.messages_author_created;
