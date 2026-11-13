\set ON_ERROR_STOP on
do $$
declare
  ev uuid := (select event_id from race);
begin
  if (select count(*) from public.messages where event_id = ev and body = 'race 00000000-0000-4000-8000-000000000000') <> 1 then
    raise exception 'FAILED: ten parallel retries should store one message';
  end if;
  if (select count(*) from public.messages where event_id = ev and kind = 'user') <> 21 then
    raise exception 'FAILED: % messages stored, want 21', (select count(*) from public.messages where event_id = ev and kind = 'user');
  end if;
  if (select count(distinct sequence) from public.messages where event_id = ev) <> (select count(*) from public.messages where event_id = ev) then
    raise exception 'FAILED: sequences must be unique';
  end if;
  raise notice 'ok - parallel sends from two devices store each message once, in one sequence';
end $$;
