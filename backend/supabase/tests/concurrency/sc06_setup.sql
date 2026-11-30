-- SC-06 acceptance 1, committed setup: one event with one place left and 20 pending requests.
-- scripts/test-db.sh then sends 20 approvals in parallel sessions (sc06_approve.sql) and checks
-- the result with sc06_check.sql. Only ever run on the throwaway test database.
\set ON_ERROR_STOP on
insert into auth.users (id, email)
select gen_random_uuid(), 'race' || n || '@sc06.test' from generate_series(0, 20) n;
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from auth.users where email like 'race%@sc06.test');
update profiles p set display_name = 'Racer ' || split_part(u.email, '@', 1), home_city_id = 'tbilisi', onboarding_state = 'complete'
from auth.users u where p.id = u.id and u.email like 'race%@sc06.test';
insert into profile_sports select id, 'football' from auth.users where email like 'race%@sc06.test';
insert into profile_languages select id, 'en' from auth.users where email like 'race%@sc06.test';
insert into profile_photos (owner_id, storage_key, slot, review_status)
select id, id || '/1', 1, 'approved' from auth.users where email like 'race%@sc06.test';

create table race (event_id uuid);
do $$
declare
  host uuid := (select id from auth.users where email = 'race0@sc06.test');
  ev uuid;
  r record;
begin
  perform set_config('request.jwt.claim.sub', host::text, false);
  ev := (public.api_event_create(jsonb_build_object(
    'title', 'Race to the last spot', 'description', 'Twenty approvals for one remaining place.',
    'sport_id', 'football', 'city_id', 'tbilisi', 'auto_accept', false,  -- the host approves (ticket 21)
    'venue', jsonb_build_object('name', 'Vake Park pitch', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', now() + interval '2 days', 'end_at', now() + interval '2 days 2 hours', 'capacity', 2,
    'event_languages', jsonb_build_array('en')), gen_random_uuid())->'data'->>'id')::uuid;
  perform public.api_event_publish(ev, null);
  for r in select id from auth.users where email like 'race%@sc06.test' and id <> host loop
    perform set_config('request.jwt.claim.sub', r.id::text, false);
    if public.api_event_request(ev, null)->'data'->>'status' <> 'pending' then
      raise exception 'setup: request not pending';
    end if;
  end loop;
  insert into race values (ev);
end $$;
grant select on race to authenticated;
