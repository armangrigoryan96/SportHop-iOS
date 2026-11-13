-- Reverts 20261112120000_my_events_attendance.sql. Afterwards re-run api_me_events(text) from
-- 20261111130000_my_joined_events.sql (create it first: this drops the two-argument version) and
-- api_event_detail from 20261111120000_memberships.sql. Completed events stay completed.
drop function if exists public.api_me_events(text, text);
drop function if exists public.api_event_attendance(uuid, uuid, text);
drop function if exists public.api_event_feedback(uuid, text);
drop function if exists public.api_event_duplicate(uuid, uuid);
drop function if exists public.complete_ended_events();
drop function if exists public.my_event_rows(uuid);
drop function if exists public.my_event_card(public.events, public.event_memberships, uuid);
drop function if exists public.event_open_request_count(public.events);
drop function if exists public.feedback_state(public.events, public.event_memberships);
drop function if exists public.attendance_open(public.events);
drop function if exists public.event_phase(public.events);
drop table if exists public.event_feedback;
