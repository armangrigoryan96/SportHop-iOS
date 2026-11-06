-- Reverts 20261106120100_access_functions.sql. Run this one first.
begin;
drop function public.api_mod_read_report(uuid);
drop function public.api_event_messages(uuid, bigint, integer);
drop function public.api_event_roster(uuid);
drop function public.api_event_private(uuid);
drop function public.api_event_summary(uuid);
drop function public.actor_can_read_event_private(uuid, uuid);
drop function public.actor_is_moderator(uuid);
drop function public.actor_is_active(uuid);
commit;
