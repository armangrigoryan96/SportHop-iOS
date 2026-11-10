-- Reverts 20261110140000_event_authoring.sql (re-run api_event_detail from
-- 20261110120000_discover_api.sql after this to drop cancel_reason from the details).
begin;
drop function public.api_venues(text, text), public.api_me_events(text), public.api_event_edit(uuid),
  public.api_event_delete(uuid), public.api_event_cancel(uuid, text), public.api_event_publish(uuid, integer),
  public.api_event_update(uuid, jsonb), public.event_for_host(uuid, uuid), public.api_event_create(jsonb, uuid),
  public.event_author_error(uuid), public.event_write(uuid, public.events, jsonb, uuid),
  public.event_audience(uuid), public.event_notify(uuid, text, text, uuid[]),
  public.event_editor_json(public.events), public.event_guest_count(uuid),
  public.event_publish_errors(public.events), public.event_time_errors(public.events),
  public.external_group_type_of(text);
drop index public.events_host_create_key;
alter table public.events drop column create_key, drop column cancel_reason;
commit;
