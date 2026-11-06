-- Reverts 20261106120000_shared_entities.sql. Deletes every event, message and report:
-- on production take a backup first and prefer a forward fix.
begin;
drop table public.deletion_jobs, public.audit_logs, public.moderation_actions, public.staff_roles,
  public.reports, public.blocks, public.outbox, public.notifications, public.chat_reads,
  public.messages, public.payment_records, public.event_memberships, public.event_private,
  public.events, public.venues;
drop type public.deletion_state, public.staff_role, public.report_state, public.report_reason,
  public.report_target, public.outbox_state, public.message_kind, public.payment_status,
  public.attendance_status, public.membership_status, public.membership_role,
  public.external_group_type, public.booking_status, public.payment_mode,
  public.moderation_visibility, public.event_status, public.venue_source;
drop extension postgis;
commit;
