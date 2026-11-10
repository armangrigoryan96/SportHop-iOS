-- Reverts 20261111120000_memberships.sql (re-run event_viewer_action and api_event_detail from
-- 20261110120000_discover_api.sql / 20261110140000_event_authoring.sql after this).
begin;
drop function public.expire_started_requests(), public.api_event_payment_update(uuid, uuid, text),
  public.api_event_payments(uuid), public.payment_json(public.payment_records, public.events),
  public.api_event_requests(uuid), public.api_event_leave(uuid),
  public.api_event_decision(uuid, uuid, text, text), public.api_event_request(uuid, text),
  public.event_place_opened(public.events, public.event_memberships),
  public.payment_visible_to_self(uuid, uuid),
  public.membership_json(public.event_memberships, public.events),
  public.membership_effective_status(public.event_memberships, public.events),
  public.member_ready(uuid), public.ms_epoch(timestamptz);
drop index public.event_memberships_user_requested;
alter table public.event_memberships drop column requested_at, drop column removal_reason;
commit;
