-- Reverts 20261114130000_chat_inbox_single.sql. Afterwards re-run chat_notify from
-- 20261114120000_notifications.sql. Merged duplicate items are not restored.
drop index if exists public.notifications_one_chat_item;
