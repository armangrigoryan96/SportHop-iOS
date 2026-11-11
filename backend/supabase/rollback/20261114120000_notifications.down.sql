-- Reverts 20261114120000_notifications.sql. Afterwards re-run event_notify from
-- 20261110140000_event_authoring.sql and outbox_max_attempts from 20261106120300_outbox_worker.sql.
drop trigger if exists events_reminders on public.events;
drop trigger if exists memberships_reminders on public.event_memberships;
drop trigger if exists chat_reads_clear_inbox on public.chat_reads;
drop trigger if exists messages_notify on public.messages;
drop function if exists public.device_token_unregistered(text, text);
drop function if exists public.push_prepare(uuid);
drop function if exists public.event_reminders();
drop function if exists public.membership_reminders();
drop function if exists public.reminders_drop(uuid, uuid);
drop function if exists public.reminders_schedule(public.events, uuid);
drop function if exists public.chat_read_clears_inbox();
drop function if exists public.chat_notify();
drop function if exists public.api_me_register_device(text, text, text);
drop function if exists public.api_me_update_notification_settings(jsonb);
drop function if exists public.api_me_notification_settings();
drop function if exists public.api_me_notifications_read(uuid[]);
drop function if exists public.api_me_notifications(text);
drop function if exists public.notification_unread_count(uuid);
drop function if exists public.notification_json(public.notifications, uuid);
drop function if exists public.notification_push_enabled(uuid, text);
drop function if exists public.notification_settings_json(uuid);
drop function if exists public.notification_category(text);
drop table if exists public.notification_settings;
drop index if exists public.notifications_unread;
alter table public.notifications drop column if exists dedupe_key;
drop index if exists public.outbox_pending_target;
delete from public.outbox where kind = 'reminder';
