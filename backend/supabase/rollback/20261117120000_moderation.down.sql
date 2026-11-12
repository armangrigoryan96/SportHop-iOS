-- Reverts 20261117120000_moderation.sql. Decisions already taken (suspensions, hidden or cancelled
-- events, removed messages) and their moderation_actions/audit_logs rows stay.
drop function if exists public.api_admin_photo_access(uuid);
drop function if exists public.api_admin_actions(uuid);
drop function if exists public.api_admin_event(uuid);
drop function if exists public.api_admin_user(uuid);
drop function if exists public.api_admin_users(text);
drop function if exists public.api_admin_attendance(uuid, uuid, text, uuid, text);
drop function if exists public.api_admin_user_reactivate(uuid, uuid, text);
drop function if exists public.api_admin_user_suspend(uuid, uuid, text);
drop function if exists public.api_admin_event_cancel(uuid, uuid, text);
drop function if exists public.event_cancel_by_moderators(uuid);
drop function if exists public.api_admin_event_visibility(uuid, boolean, uuid, text);
drop function if exists public.api_admin_message_remove(uuid, uuid, text);
drop function if exists public.api_admin_report_update(uuid, text, text);
drop function if exists public.api_admin_report(uuid);
drop function if exists public.admin_target_json(public.report_target, uuid);
drop function if exists public.api_admin_reports(text);
drop function if exists public.api_admin_me();
drop function if exists public.admin_report_row(public.reports);
drop function if exists public.admin_actions_json(uuid, uuid);
drop function if exists public.admin_read(uuid, text, uuid);
drop function if exists public.admin_record(uuid, uuid, text, public.report_target, uuid, text);
drop function if exists public.admin_input_error(uuid, text);
drop function if exists public.admin_denied();
drop function if exists public.admin_actor();
