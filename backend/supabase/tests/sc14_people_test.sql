-- Ticket 14 database tests: People opt-in, city list (filters, blocks, dates, paging, no
-- locations), skill levels, rate limit and invites.
-- Plain SQL: run with scripts/test-db.sh. Everything is rolled back.
\set ON_ERROR_STOP on
\o /dev/null
begin;

create function pg_temp.check(ok boolean, what text) returns void language plpgsql as $$
begin
  if ok is not true then raise exception 'FAILED: %', what; end if;
  raise notice 'ok - %', what;
end $$;

create function pg_temp.act_as(uid uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(uid::text, ''), true);
  if uid is null then set local role anon; else set local role authenticated; end if;
end $$;

create temp table t (name text primary key, id uuid);
grant select, insert on t to anon, authenticated, service_role;

create function pg_temp.u(name text) returns uuid language sql as $$ select id from t where t.name = $1 $$;
create function pg_temp.as_(name text) returns void language sql as $$ select pg_temp.act_as(pg_temp.u(name)) $$;
create function pg_temp.err(answer jsonb) returns text language sql as $$ select answer->'error'->>'code' $$;
create function pg_temp.at(hours numeric) returns text language sql as $$
  select to_char((now() + hours * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;
-- Names in the viewer's list (one page, no filters unless given).
create function pg_temp.names(answer jsonb) returns text[] language sql as $$
  select coalesce(array_agg(x->>'first_name' order by x->>'first_name'), '{}')
  from jsonb_array_elements(answer->'data') x
$$;
create function pg_temp.people(sport text default null, lvl text default null, w text default null) returns text[]
language sql as $$ select pg_temp.names(public.api_city_people('tbilisi', null, sport, lvl, w)) $$;
create function pg_temp.notes(who text, kind text) returns integer language sql security definer as $$
  select count(*)::integer from public.notifications where owner_id = pg_temp.u(who) and type = kind $$;
create function pg_temp.clear_hits() returns void language sql security definer as $$ delete from public.rate_hits $$;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc14.test'
from unnest(array['viewer', 'ann', 'bob', 'cat', 'dan', 'eve', 'hidden', 'nophoto']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc14.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete',
  about = 'Plays every weekend'
from t where p.id = t.id;
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t;
insert into profile_photos (owner_id, storage_key, slot, review_status)
select id, name || '/1', 1, 'approved' from t where name <> 'nophoto';

-- Opt-in --------------------------------------------------------------------------------------------
select pg_temp.as_('viewer');
select pg_temp.check(public.api_me() #>> '{data,people,visible}' = 'false', 'People is off by default');
select pg_temp.check(pg_temp.people() = '{}', 'nobody who has not opted in is listed');

select pg_temp.as_('ann');
select pg_temp.check(public.api_me_update_people('{"visible": true}') #>> '{data,people,city_id}' = 'tbilisi',
  'turning People on uses the home city by default');
select pg_temp.as_('bob');
select public.api_me_update_people(jsonb_build_object('visible', true, 'city_id', 'tbilisi',
  'from', (current_date + 10)::text, 'until', (current_date + 20)::text));
select pg_temp.as_('cat');
select public.api_me_update_people('{"visible": true, "city_id": "tbilisi"}');
select public.api_me_update_profile('{"skill_levels": {"football": "advanced"}}');
select pg_temp.as_('dan');
select public.api_me_update_people('{"visible": true, "city_id": "tbilisi"}');
select pg_temp.as_('eve');
select public.api_me_update_people('{"visible": true, "city_id": "tbilisi"}');
select public.api_me_update_people('{"visible": false}');
select pg_temp.as_('nophoto');
select public.api_me_update_people('{"visible": true, "city_id": "tbilisi"}');

select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(public.api_me_update_people('{"visible": "yes"}')) = 'VALIDATION', 'visible must be a boolean');
select pg_temp.check(pg_temp.err(public.api_me_update_people('{"visible": true, "city_id": "nowhere"}')) = 'VALIDATION',
  'an unknown city is rejected');
select pg_temp.check(pg_temp.err(public.api_me_update_people(jsonb_build_object('visible', true,
  'from', (current_date + 5)::text, 'until', (current_date + 2)::text))) = 'VALIDATION', 'until before from is rejected');
select pg_temp.check(pg_temp.err(public.api_me_update_people('{"visible": true, "lat": 41.7}')) = 'VALIDATION',
  'coordinates are not accepted');

-- Skill levels ------------------------------------------------------------------------------------
select pg_temp.as_('cat');
select pg_temp.check(public.api_me() #>> '{data,profile,skill_levels,football}' = 'advanced', 'my skill level is saved');
select pg_temp.check(pg_temp.err(public.api_me_update_profile('{"skill_levels": {"football": "pro"}}')) = 'VALIDATION',
  'an unknown level is rejected');
select pg_temp.check(pg_temp.err(public.api_me_update_profile('{"skill_levels": {"football": "beginner"}, "sports": []}')) = 'VALIDATION',
  'a bad field elsewhere keeps the level unchanged');
select pg_temp.check(public.api_me() #>> '{data,profile,skill_levels,football}' = 'advanced', 'the level is still advanced');
select pg_temp.as_('viewer');
select pg_temp.check(public.api_profile(pg_temp.u('cat')) #>> '{data,skill_levels,football}' = 'advanced',
  'others see the level on the profile');

-- The list ----------------------------------------------------------------------------------------
select pg_temp.as_('viewer');
select pg_temp.check(pg_temp.people() = '{Ann,Bob,Cat,Dan,Nophoto}',
  'opted-in members are listed, with or without a photo; switched off ones are not');
select pg_temp.check(pg_temp.people(w => 'now') = '{Ann,Cat,Dan,Nophoto}', '"here now" leaves out people arriving later');
select pg_temp.check(pg_temp.people(w => 'soon') = '{Bob}', '"arriving soon" shows only people arriving later');
select pg_temp.check(pg_temp.people('football', 'advanced') = '{Cat}', 'the sport + level filter works');
select pg_temp.check(pg_temp.people(lvl => 'advanced') = '{Cat}', 'the level filter works on its own');
select pg_temp.check(pg_temp.people('tennis') = '{}', 'the sport filter works');
select pg_temp.check(not exists (
    select 1 from jsonb_array_elements(public.api_city_people('tbilisi', null, null, null, null)->'data') x, jsonb_object_keys(x) k
    where k not in ('id', 'first_name', 'photo_id', 'sports', 'here_from', 'here_until', 'about')),
  'items carry no coordinates, neighbourhood or other fields');
select pg_temp.check((select bool_and(x->>'first_name' not like '% %')
    from jsonb_array_elements(public.api_city_people('tbilisi', null, null, null, null)->'data') x), 'only first names');
select pg_temp.check(pg_temp.names(public.api_city_people('yerevan', null, null, null, null)) = '{}',
  'another city lists nobody from Tbilisi');
select pg_temp.check(pg_temp.err(public.api_city_people('moscow', null, null, null, null)) = 'NOT_FOUND',
  'a city that is not open for browsing answers 404');
select pg_temp.as_('ann');
select pg_temp.check(not ('Ann' = any (pg_temp.people())), 'I am not listed to myself');

-- Blocks hide people both ways.
select pg_temp.as_('viewer');
select public.api_block(pg_temp.u('dan'));
select pg_temp.check(not ('Dan' = any (pg_temp.people())), 'a member I blocked is not listed');
select pg_temp.as_('dan');
select pg_temp.check(not ('Viewer' = any (pg_temp.people())), 'the blocked member does not see me either');
select public.api_me_update_people('{"visible": false}');
select pg_temp.as_('viewer');
select public.api_me_update_people('{"visible": true}');
select pg_temp.as_('ann');
select pg_temp.check('Viewer' = any (pg_temp.people()), 'others see me once I opt in');
select pg_temp.as_('dan');
select pg_temp.check(not ('Viewer' = any (pg_temp.people())), 'the block still hides me after opting in');

-- Past "until" dates drop out.
reset role;
update profiles set people_until = current_date - 2 where id = pg_temp.u('ann');
select pg_temp.as_('viewer');
select pg_temp.check(not ('Ann' = any (pg_temp.people())), 'a stay that has ended is not listed');

-- Paging: 25 more people, pages of 20 without repeats.
reset role;
insert into auth.users (id, email) select gen_random_uuid(), 'p' || n || '@sc14page.test' from generate_series(1, 25) n;
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from auth.users where email like '%@sc14page.test');
update profiles p set display_name = 'Page' || split_part(u.email, '@', 1), home_city_id = 'tbilisi',
  onboarding_state = 'complete', people_visible = true, people_city_id = 'tbilisi', people_listed_at = now()
from auth.users u where p.id = u.id and u.email like '%@sc14page.test';
insert into profile_photos (owner_id, storage_key, slot, review_status)
select id, id::text || '/1', 1, 'approved' from auth.users where email like '%@sc14page.test';
select pg_temp.as_('viewer');
create temp table pages as
  select public.api_city_people('tbilisi', null, null, null, null) first_page;
grant select on pages to authenticated;
select pg_temp.check((select jsonb_array_length(first_page->'data') = 20 and first_page ? 'next_cursor' from pages),
  'the first page has 20 people and a cursor');
select pg_temp.check((select jsonb_array_length(
    public.api_city_people('tbilisi', first_page->>'next_cursor', null, null, null)->'data') = 8
    and not exists (
      select 1 from jsonb_array_elements(first_page->'data') a,
        jsonb_array_elements(public.api_city_people('tbilisi', first_page->>'next_cursor', null, null, null)->'data') b
      where a->>'id' = b->>'id') from pages),
  'the second page has the rest with no repeats');
select pg_temp.check(pg_temp.err(public.api_city_people('tbilisi', 'garbage', null, null, null)) = 'VALIDATION', 'a bad cursor is rejected');

-- Guests and unfinished accounts.
reset role;
select pg_temp.check(not has_function_privilege('anon', 'public.api_city_people(text, text, text, text, text)', 'execute'),
  'guests cannot call the list');

-- Rate limit: 60 requests in five minutes.
reset role;
select pg_temp.clear_hits();
select pg_temp.as_('viewer');
select public.api_city_people('tbilisi', null, null, null, null) from generate_series(1, 60);
select pg_temp.check(pg_temp.err(public.api_city_people('tbilisi', null, null, null, null)) = 'RATE_LIMITED',
  'the 61st request in five minutes is refused');

-- Invites -----------------------------------------------------------------------------------------
select pg_temp.as_('viewer');
create temp table ev as select (public.api_event_create(jsonb_build_object(
    'title', 'Football tonight', 'description', 'Friendly five-a-side, all levels welcome.',
    'sport_id', 'football', 'city_id', 'tbilisi',
    'venue', jsonb_build_object('name', 'Vake Park pitch', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', pg_temp.at(30), 'end_at', pg_temp.at(32), 'capacity', 8,
    'event_languages', jsonb_build_array('en'), 'payment_mode', 'free', 'price_minor', 0),
    gen_random_uuid())->'data'->>'id')::uuid id;
grant select on ev to authenticated;
select public.api_event_publish((select id from ev), null);
select pg_temp.check(public.api_event_invite((select id from ev), pg_temp.u('cat')) ? 'data', 'the host invites a listed member');
select public.api_event_invite((select id from ev), pg_temp.u('cat'));
select pg_temp.check(pg_temp.notes('cat', 'event_invite') = 1, 'the invitee gets one inbox item, even if invited twice');
select pg_temp.check(pg_temp.err(public.api_event_invite((select id from ev), pg_temp.u('eve'))) = 'NOT_FOUND',
  'members who are not in People cannot be invited');
select pg_temp.check(pg_temp.err(public.api_event_invite((select id from ev), pg_temp.u('dan'))) = 'NOT_FOUND',
  'a blocked member cannot be invited');
select pg_temp.as_('cat');
select pg_temp.check(pg_temp.err(public.api_event_invite((select id from ev), pg_temp.u('bob'))) = 'NOT_FOUND',
  'only the host can invite to an event');
select public.api_event_request((select id from ev), null);
select pg_temp.as_('viewer');
select pg_temp.check(pg_temp.err(public.api_event_invite((select id from ev), pg_temp.u('cat'))) = 'ALREADY_MEMBER',
  'someone who already asked to join is not invited');

reset role;
rollback;
