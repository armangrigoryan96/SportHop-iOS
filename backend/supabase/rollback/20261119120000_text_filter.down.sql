-- Reverts 20261119120000_text_filter.sql. Text saved while the filter was on stays as it is.
drop trigger if exists memberships_text_filter on public.event_memberships;
drop trigger if exists messages_text_filter on public.messages;
drop trigger if exists events_text_filter on public.events;
drop trigger if exists profiles_text_filter on public.profiles;
drop function if exists public.text_filter_guard();
drop function if exists public.text_allowed(text);
drop function if exists public.text_skeleton(text);
drop table if exists public.text_filter_rules;
