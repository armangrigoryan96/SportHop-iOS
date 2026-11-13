-- SC-03 database tests: profile edit (PATCH /v1/me/profile) and member profile view
-- (GET /v1/profiles/:id). Plain SQL (no pgTAP): run with scripts/test-db.sh. Everything is rolled back.
\set ON_ERROR_STOP on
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

create function pg_temp.expect_denied(statement text, what text) returns void language plpgsql as $$
begin
  execute statement;
  raise exception 'FAILED: % (statement was allowed)', what;
exception when insufficient_privilege then
  raise notice 'ok - %', what;
end $$;

grant execute on all functions in schema pg_temp to anon, authenticated;

-- Fixtures ----------------------------------------------------------------------------------------
create temp table t (name text primary key, id uuid);
grant select on t to anon, authenticated;

insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc03.test' from unnest(array[
  'viewer', 'member', 'unfinished', 'suspended', 'blocker']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc03.test';

update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = 'v', privacy_version = 'v', guidelines_version = 'v', guidelines_shown_at = now()
where user_id in (select id from t where name <> 'unfinished');
update account_private set account_state = 'suspended' where user_id = (select id from t where name = 'suspended');
update account_private set date_of_birth = '1990-01-01', adult_confirmed_at = now()
where user_id = (select id from t where name = 'unfinished');
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi',
  about = 'Plays on weekends', onboarding_state = 'complete'
from t where p.id = t.id and t.name <> 'unfinished';
update profiles set onboarding_state = 'profile' where id = (select id from t where name = 'unfinished');
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t;
insert into profile_countries_played
  select (select id from t where name = 'member'), c from unnest(array['AM', 'GE']) c;
insert into profile_photos (owner_id, storage_key, slot, review_status)
select (select id from t where name = 'member'), k, s, r::photo_review_status from (values
  ('member/1', 1, 'approved'), ('member/2', 2, 'pending'), ('member/3', 3, 'rejected')) v(k, s, r);
insert into blocks values ((select id from t where name = 'blocker'), (select id from t where name = 'viewer'));

-- Guests --------------------------------------------------------------------------------------------
select pg_temp.act_as(null);
select pg_temp.expect_denied(format('select public.api_profile(%L)', (select id from t where name = 'member')),
  'guest cannot read member profiles');
select pg_temp.expect_denied('select public.api_me_update_profile(''{"about": "x"}'')',
  'guest cannot edit a profile');
reset role;

-- Member view ----------------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'viewer'));
create temp table r as select public.api_profile((select id from t where name = 'member')) -> 'data' as d;
reset role;
select pg_temp.check((select d ->> 'display_name' from r) = 'Member Person', 'member sees the display name');
select pg_temp.check(
  (select array(select jsonb_object_keys(d) order by 1) from r) = array[
    'about', 'countries_played', 'display_name', 'home_city_id', 'home_country', 'id', 'is_self',
    'languages', 'neighborhood', 'photos', 'pronouns', 'skill_levels', 'sports'],
  'member view has only allowlisted fields (no email, DOB, provider, account state)');
select pg_temp.check((select d -> 'photos' from r) = jsonb_build_array(jsonb_build_object(
    'id', (select id from profile_photos where storage_key = 'member/1'), 'slot', 1)),
  'only approved photos appear, without storage keys');
select pg_temp.check((select d -> 'countries_played' from r) = '[]', 'countries are hidden unless opted in');

update profiles set show_countries_played = true where id = (select id from t where name = 'member');
select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check(public.api_profile((select id from t where name = 'member')) -> 'data' -> 'countries_played' = '["AM", "GE"]',
  'opted-in countries are shown');
select pg_temp.check(public.api_profile((select id from t where name = 'viewer')) -> 'data' ->> 'is_self' = 'true',
  'own profile is marked as self');
select pg_temp.check(public.api_profile((select id from t where name = 'unfinished')) -> 'error' ->> 'status' = '404',
  'unfinished profile is not visible');
select pg_temp.check(public.api_profile((select id from t where name = 'suspended')) -> 'error' ->> 'status' = '404',
  'suspended profile is not visible');
select pg_temp.check(public.api_profile((select id from t where name = 'blocker')) -> 'error' ->> 'status' = '404',
  'blocked member cannot see the blocker');
select pg_temp.check(public.api_profile(gen_random_uuid()) -> 'error' ->> 'status' = '404',
  'unknown profile answers 404');
reset role;
select pg_temp.act_as((select id from t where name = 'blocker'));
select pg_temp.check(public.api_profile((select id from t where name = 'viewer')) -> 'error' ->> 'status' = '404',
  'blocker cannot see the blocked member');
reset role;
select pg_temp.act_as((select id from t where name = 'unfinished'));
select pg_temp.check(public.api_profile((select id from t where name = 'member')) -> 'error' ->> 'status' = '403',
  'unfinished account cannot view members');
reset role;

-- Profile edit ----------------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check(public.api_me_update_profile(
    '{"about": "New text", "sports": ["tennis", "padel"], "countries_played": ["AM"], "show_countries_played": true}')
    -> 'data' -> 'profile' ->> 'about' = 'New text',
  'profile edit saves and returns /v1/me');
reset role;
select pg_temp.check((select array_agg(sport_id order by sport_id) from profile_sports where user_id = (select id from t where name = 'viewer'))
    = array['padel', 'tennis'], 'sports are replaced');
select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check(public.api_me_update_profile(format('{"about": "%s"}', repeat('a', 501))::jsonb)
    -> 'error' -> 'field_errors' ->> 'about' = 'too_long', 'about is limited to 500 characters');
select pg_temp.check(public.api_me_update_profile('{"sports": []}') -> 'error' -> 'field_errors' ->> 'sports' = 'required',
  'sports cannot be emptied');
select pg_temp.check(public.api_me_update_profile(format('{"sports": %s}',
    (select jsonb_agg('s' || i) from generate_series(1, 9) i))::jsonb)
    -> 'error' -> 'field_errors' ->> 'sports' = 'too_many', 'at most 8 sports');
select pg_temp.check(public.api_me_update_profile('{"languages": ["EN"]}') -> 'error' -> 'field_errors' ->> 'languages' = 'invalid',
  'language codes are validated');
select pg_temp.check(public.api_me_update_profile(format('{"countries_played": %s}',
    (select jsonb_agg(chr(65 + i / 26) || chr(65 + i % 26)) from generate_series(0, 50) i))::jsonb)
    -> 'error' -> 'field_errors' ->> 'countries_played' = 'too_many', 'at most 50 countries');
select pg_temp.check(public.api_me_update_profile('{"countries_played": ["xx"]}') -> 'error' -> 'field_errors' ->> 'countries_played' = 'invalid',
  'country codes are validated');
select pg_temp.check(public.api_me_update_profile('{"date_of_birth": "2010-01-01"}') -> 'error' -> 'field_errors' ->> 'date_of_birth' = 'unknown_field',
  'date of birth cannot be changed through profile edit');
select pg_temp.check(public.api_me_update_profile('{"skip_steps": ["about"]}') -> 'error' ->> 'code' = 'VALIDATION',
  'onboarding-only fields are rejected');
reset role;
select pg_temp.act_as((select id from t where name = 'suspended'));
select pg_temp.check(public.api_me_update_profile('{"about": "x"}') -> 'error' ->> 'code' = 'ACCOUNT_SUSPENDED',
  'suspended account cannot edit');
reset role;

rollback;
