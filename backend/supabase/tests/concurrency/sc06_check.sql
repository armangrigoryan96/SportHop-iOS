\set ON_ERROR_STOP on
do $$
declare
  ev uuid := (select event_id from race);
begin
  if public.event_accepted_count(ev) <> 2 then
    raise exception 'FAILED: % accepted, capacity 2', public.event_accepted_count(ev);
  end if;
  if (select count(*) from public.event_memberships where event_id = ev and status = 'pending') <> 19 then
    raise exception 'FAILED: the other 19 requests should stay pending';
  end if;
  raise notice 'ok - twenty concurrent approvals for one place admit exactly one';
end $$;
