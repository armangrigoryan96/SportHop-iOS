-- Reverts 20261113130000_chat_hide_private.sql. First re-run message_visible from
-- 20261113120000_event_chat.sql (it reads the table dropped here), then this, then api_event_detail
-- from 20261112120000_my_events_attendance.sql.
drop function if exists public.api_message_hide(uuid);
drop table if exists public.message_hides;
