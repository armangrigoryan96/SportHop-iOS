-- SC-02 database tests: age gate, consent versions, onboarding, readiness and access rules.
-- Plain SQL (no pgTAP): run with scripts/test-db.sh. Everything is rolled back.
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

create temp table t (name text primary key, id uuid);
grant select on t to anon, authenticated;
insert into auth.users (id, email, raw_user_meta_data)
select gen_random_uuid(), email, meta::jsonb from (values
  ('relay@privaterelay.appleid.com', '{"full_name": "Ana Example"}'),
  ('minor@example.com', '{}'),
  ('other@example.com', '{}')) v(email, meta);
insert into t select 'adult', id from auth.users where email = 'relay@privaterelay.appleid.com';
insert into t select 'minor', id from auth.users where email = 'minor@example.com';
insert into t select 'other', id from auth.users where email = 'other@example.com';

-- Account creation and provider name -------------------------------------------------------
select pg_temp.check(
  (select count(*) from account_private where user_id in (select id from t)) = 3
  and (select count(*) from profiles where id in (select id from t)) = 3,
  'new auth users get private account and inactive profile');
select pg_temp.check(
  (select provider_name from account_private where user_id = (select id from t where name = 'adult')) = 'Ana Example',
  'Apple relay email user keeps the supplied name');
update auth.users set raw_user_meta_data = '{"provider": "apple"}' where id = (select id from t where name = 'adult');
select pg_temp.check(
  (select provider_name from account_private where user_id = (select id from t where name = 'adult')) = 'Ana Example',
  'later sign-in without a name does not overwrite it with null');

-- Direct table access is denied ---------------------------------------------------------------
select pg_temp.act_as(null);
select pg_temp.expect_denied('select * from profiles', 'guest cannot read profiles table');
select pg_temp.expect_denied('select * from account_private', 'guest cannot read account_private');
select pg_temp.expect_denied('select api_me()', 'guest cannot call api_me');
select pg_temp.check((api_config() -> 'data' -> 'cities' -> 0 ->> 'id') = 'tbilisi', 'guest can read config');
select pg_temp.check(api_config() -> 'data' ? 'support_email', 'config has support_email');
select pg_temp.expect_denied('select * from app_settings', 'guest cannot read app_settings');
reset role;

select pg_temp.act_as((select id from t where name = 'adult'));
select pg_temp.expect_denied('select date_of_birth from account_private', 'user cannot read account_private directly');
select pg_temp.expect_denied(
  $$update account_private set account_state = 'active'$$, 'user cannot activate themselves directly');
select pg_temp.expect_denied('insert into profile_photos (owner_id, storage_key, slot, review_status) '
  || 'values (auth.uid(), ''x'', 1, ''approved'')', 'user cannot approve own photo');

-- Age gate ----------------------------------------------------------------------------------------
select pg_temp.check(api_me() #>> '{data,onboarding,next_step}' = 'age_gate', 'new user starts at the age gate');
select pg_temp.check(api_me() #>> '{data,participation,ready}' = 'false', 'new user cannot join or host');
select pg_temp.check(api_me() #>> '{data,suggested_display_name}' = 'Ana Example', 'provider name is suggested');
select pg_temp.check(api_me() #> '{data}' ? 'date_of_birth' = false, '/me has no DOB');

select pg_temp.check(
  api_me_update_onboarding('{"display_name": "Ana"}') #>> '{error,code}' = 'AGE_GATE_REQUIRED',
  'profile fields are rejected before the age gate');
select pg_temp.check(
  api_me_update_onboarding('{"date_of_birth": "1990-01-01", "confirm_adult": true}') #> '{error,field_errors}'
    ?& array['accepted_terms_version', 'accepted_privacy_version', 'acknowledged_guidelines_version'],
  'age gate requires terms, privacy and guidelines');
select pg_temp.check(
  api_me_update_onboarding('{"date_of_birth": "1990-01-01", "confirm_adult": true,
    "accepted_terms_version": "2020-01-01", "accepted_privacy_version": "2026-11-05",
    "acknowledged_guidelines_version": "2026-11-05"}') #>> '{error,field_errors,accepted_terms_version}'
    = 'outdated_version',
  'outdated terms version is rejected');
select pg_temp.check(
  api_me_update_onboarding('{"date_of_birth": "1990-02-30", "confirm_adult": true,
    "accepted_terms_version": "2026-11-05", "accepted_privacy_version": "2026-11-05",
    "acknowledged_guidelines_version": "2026-11-05"}') #>> '{error,field_errors,date_of_birth}' = 'invalid',
  'impossible date is rejected');
select pg_temp.check(
  api_me_update_onboarding('{"date_of_birth": "1990-01-01", "confirm_adult": false,
    "accepted_terms_version": "2026-11-05", "accepted_privacy_version": "2026-11-05",
    "acknowledged_guidelines_version": "2026-11-05"}') #>> '{error,field_errors,confirm_adult}' = 'required',
  '18+ confirmation is required');
select pg_temp.check(
  api_me_update_onboarding('{"date_of_birth": "1990-01-01", "role": "moderator"}') #>> '{error,field_errors,role}'
    = 'unknown_field',
  'unknown fields are rejected');

select pg_temp.check(
  api_me_update_onboarding('{"date_of_birth": "1990-01-01", "confirm_adult": true,
    "accepted_terms_version": "2026-11-05", "accepted_privacy_version": "2026-11-05",
    "acknowledged_guidelines_version": "2026-11-05"}') #>> '{data,onboarding,next_step}' = 'profile',
  'adult passes the age gate');
select pg_temp.check(api_me() #>> '{data,account_state}' = 'pending', 'profile is not activated yet');
select pg_temp.check(
  api_me_update_onboarding('{"date_of_birth": "2015-01-01", "confirm_adult": true,
    "accepted_terms_version": "2026-11-05", "accepted_privacy_version": "2026-11-05",
    "acknowledged_guidelines_version": "2026-11-05"}') #>> '{error,code}' = 'AGE_ALREADY_VERIFIED',
  'DOB cannot be changed after verification');

-- Under 18 ---------------------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'minor'));
select pg_temp.check(
  api_me_update_onboarding(jsonb_build_object('date_of_birth', (current_date - interval '17 years')::date,
    'confirm_adult', true, 'accepted_terms_version', '2026-11-05', 'accepted_privacy_version', '2026-11-05',
    'acknowledged_guidelines_version', '2026-11-05')) #>> '{error,code}' = 'AGE_REQUIREMENT_NOT_MET',
  'under-18 is rejected');
select pg_temp.check(
  api_me_update_onboarding(jsonb_build_object('date_of_birth', '1990-01-01', 'confirm_adult', true,
    'accepted_terms_version', '2026-11-05', 'accepted_privacy_version', '2026-11-05',
    'acknowledged_guidelines_version', '2026-11-05')) #>> '{error,code}' = 'AGE_REQUIREMENT_NOT_MET',
  'rejected minor cannot retry with another date');
select pg_temp.check(api_me() #>> '{data,onboarding,next_step}' = 'blocked', 'rejected minor is blocked');
reset role;
select pg_temp.check(
  (select account_state = 'age_rejected' and date_of_birth is null
   from account_private where user_id = (select id from t where name = 'minor')),
  'minor DOB is not stored and account is age_rejected');
select pg_temp.check(
  (select onboarding_state = 'age_gate' and display_name is null
   from profiles where id = (select id from t where name = 'minor')),
  'no public profile for a minor');

-- Profile -----------------------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'adult'));
select pg_temp.check(
  api_me_update_onboarding('{"display_name": " A ", "sports": ["chess"], "languages": ["english"],
    "home_city_id": "atlantis"}') #> '{error,field_errors}'
    = '{"display_name": "too_short", "sports": "invalid", "languages": "invalid", "home_city_id": "invalid"}',
  'profile fields are validated');
select pg_temp.check(
  api_me_update_onboarding('{"sports": ["football","tennis","basketball","volleyball","badminton","padel",
    "running","table_tennis","football"]}') #>> '{data,onboarding,next_step}' = 'profile',
  'duplicate sports are collapsed (8 distinct allowed)');
select pg_temp.check(
  api_me_update_onboarding('{"sports": []}') #>> '{error,field_errors,sports}' = 'required',
  'at least one sport is required');
select pg_temp.check(
  api_me_update_onboarding(jsonb_build_object('about', repeat('x', 501))) #>> '{error,field_errors,about}' = 'too_long',
  'about is limited to 500 characters');

select pg_temp.check(
  api_me_update_onboarding('{"display_name": "Ana", "home_city_id": "tbilisi", "sports": ["tennis"],
    "languages": ["en", "ru"]}') #>> '{data,account_state}' = 'active',
  'mandatory fields activate the profile');
select pg_temp.check(api_me() #>> '{data,onboarding,state}' = 'complete', 'onboarding is complete');
select pg_temp.check(api_me() #>> '{data,onboarding,next_step}' = 'photos', 'optional photo step comes next');
select pg_temp.check(api_me() #> '{data,participation,missing}' = '["approved_photo"]',
  'joining/hosting still needs an approved photo');
select pg_temp.check(api_me() #> '{data,profile,sports}' = '["tennis"]', 'sports are replaced as a set');

select pg_temp.check(
  api_me_update_onboarding('{"skip_steps": ["photos"]}') #>> '{data,onboarding,next_step}' = 'about',
  'photos step can be skipped');
select pg_temp.check(
  api_me_update_onboarding('{"skip_steps": ["about"]}') #>> '{data,onboarding,next_step}' = 'done',
  'about step can be skipped');

reset role;
insert into profile_photos (owner_id, storage_key, slot)
  values ((select id from t where name = 'adult'), 'photos/a/1.jpg', 1);
select pg_temp.act_as((select id from t where name = 'adult'));
select pg_temp.check(api_me() #>> '{data,participation,photo_review_pending}' = 'true', 'pending photo is explained');
select pg_temp.check(api_me() #>> '{data,participation,ready}' = 'true', 'a photo in review is enough to take part (SC-10)');
reset role;
update profile_photos set review_status = 'rejected' where owner_id = (select id from t where name = 'adult');
select pg_temp.act_as((select id from t where name = 'adult'));
select pg_temp.check(api_me() #>> '{data,participation,ready}' = 'false'
    and api_me() #> '{data,participation,missing}' = '["approved_photo"]', 'a rejected photo is not enough');
reset role;
update profile_photos set review_status = 'approved' where owner_id = (select id from t where name = 'adult');
select pg_temp.act_as((select id from t where name = 'adult'));
select pg_temp.check(api_me() #>> '{data,participation,ready}' = 'true', 'approved photo makes the user ready');

-- New terms version -----------------------------------------------------------------------------------------
reset role;
update legal_documents set is_current = false where kind = 'terms';
insert into legal_documents (kind, version, url, is_current) values ('terms', '2026-12-01', 'https://sporthop.app/terms', true);
select pg_temp.act_as((select id from t where name = 'adult'));
select pg_temp.check(api_me() #>> '{data,onboarding,next_step}' = 'consent_update', 'new terms must be accepted');
select pg_temp.check(api_me() #>> '{data,participation,ready}' = 'false', 'not ready until new terms are accepted');
select pg_temp.check(
  api_me_update_onboarding('{"accepted_terms_version": "2026-12-01", "accepted_privacy_version": "2026-11-05",
    "acknowledged_guidelines_version": "2026-11-05"}') #>> '{data,participation,ready}' = 'true',
  'accepting the new version restores readiness');

-- Isolation between accounts --------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'other'));
select pg_temp.check(api_me() #>> '{data,id}' = (select id::text from t where name = 'other'), '/me is the caller only');
select pg_temp.check(api_me() #>> '{data,profile,display_name}' is null, 'other account sees none of the first');

-- Devices and analytics --------------------------------------------------------------------------------------
reset role;
insert into device_tokens (installation_id, owner_id, platform, token)
  values ('install-0001', (select id from t where name = 'adult'), 'ios', 'tok');
select pg_temp.act_as((select id from t where name = 'other'));
select pg_temp.check(api_me_unregister_device('install-0001') ? 'data', 'unregistering an unknown device is a no-op');
reset role;
select pg_temp.check((select count(*) from device_tokens) = 1, 'cannot unregister another account''s device');
select pg_temp.act_as((select id from t where name = 'adult'));
select pg_temp.check(api_me_unregister_device('install-0001') ? 'data', 'sign-out unregisters this installation');
reset role;
select pg_temp.check((select count(*) from device_tokens) = 0, 'device token removed');

select pg_temp.act_as((select id from t where name = 'adult'));
select pg_temp.check(
  api_record_analytics('[
    {"event_name": "app_opened", "app_version": "0.1.0", "platform": "ios", "timestamp": "2026-11-05T10:00:00Z"},
    {"event_name": "app_opened", "app_version": "0.1.0", "platform": "ios", "timestamp": "2026-11-05T10:00:00Z",
     "email": "leak@example.com"}]') #>> '{data,accepted}' = '1',
  'analytics drops events with non-allowlisted properties');
reset role;
select pg_temp.check(
  (select account_id from analytics_events where received_at = now()) = (select id from t where name = 'adult'),
  'analytics account id comes from the session');

-- Constraints hold even for privileged writes -----------------------------------------------------------------
do $$
begin
  update account_private set account_state = 'active', date_of_birth = null
  where user_id = (select id from t where name = 'other');
  raise exception 'FAILED: active account without DOB was allowed';
exception when check_violation then
  raise notice 'ok - database rejects an active account without age verification';
end $$;
do $$
begin
  update account_private set date_of_birth = current_date - interval '10 years', adult_confirmed_at = now()
  where user_id = (select id from t where name = 'other');
  raise exception 'FAILED: under-18 DOB was allowed';
exception when check_violation then
  raise notice 'ok - database rejects an under-18 DOB';
end $$;

rollback;
