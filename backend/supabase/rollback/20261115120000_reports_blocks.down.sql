-- Reverts 20261115120000_reports_blocks.sql. Afterwards re-run api_event_detail from
-- 20261113130000_chat_hide_private.sql. Blocks and reports made in the meantime stay; memberships
-- ended by a block are not restored.
drop function if exists public.api_me_blocks();
drop function if exists public.api_unblock(uuid);
drop function if exists public.api_block(uuid);
drop function if exists public.api_me_reports();
drop function if exists public.api_report_create(text, uuid, text, text);
drop function if exists public.report_json(public.reports);
drop index if exists public.reports_target;
alter table public.reports drop column if exists evidence;
