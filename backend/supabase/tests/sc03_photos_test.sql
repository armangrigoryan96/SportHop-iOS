-- SC-03 database tests: photo upload intents, commit, slots, reorder, delete and view access.
-- File checks and metadata stripping are tested in functions/api/jpeg.test.ts.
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

grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- Fixtures ----------------------------------------------------------------------------------------
create temp table t (name text primary key, id uuid);
create temp table up (name text primary key, id uuid, key text);
grant select on t to anon, authenticated, service_role;
grant all on up to anon, authenticated, service_role;

insert into auth.users (id, email)
select gen_random_uuid(), name || '@photos.test' from unnest(array['owner', 'viewer', 'blocked', 'nodob']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@photos.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = current_legal_version('terms'), privacy_version = current_legal_version('privacy'),
  guidelines_version = current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t where name <> 'nodob');
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id and t.name <> 'nodob';
insert into profile_sports select id, 'football' from t where name <> 'nodob';
insert into profile_languages select id, 'en' from t where name <> 'nodob';
insert into blocks values ((select id from t where name = 'owner'), (select id from t where name = 'blocked'));

create function pg_temp.intent(who text, slot integer, label text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.act_as((select id from t where name = who));
  r := public.api_photo_upload_intent(slot);
  if r ? 'data' then
    insert into up values (label, (r -> 'data' ->> 'upload_id')::uuid, r -> 'storage' ->> 'upload_key');
  end if;
  return r;
end $$;

create function pg_temp.commit(label text, who text) returns jsonb language plpgsql as $$
begin
  set local role service_role;
  return public.photo_commit_upload((select id from up where name = label), (select id from t where name = who));
end $$;

-- Upload intents ----------------------------------------------------------------------------------
select pg_temp.check(pg_temp.intent('owner', 1, 'a') -> 'data' ->> 'slot' = '1', 'upload intent for slot 1');
reset role;
select pg_temp.check((select key from up where name = 'a') like (select id from t where name = 'owner')::text || '/%.jpg',
  'storage key lives in the owner''s folder');
select pg_temp.check(pg_temp.intent('owner', 4, 'x') -> 'error' -> 'field_errors' ->> 'slot' = 'invalid', 'slot 4 does not exist');
reset role;
select pg_temp.check(pg_temp.intent('owner', 0, 'x') -> 'error' ->> 'status' = '400', 'slot 0 does not exist');
reset role;
select pg_temp.check(pg_temp.intent('nodob', 1, 'x') -> 'error' ->> 'code' = 'AGE_GATE_REQUIRED', 'photos need the age check first');
reset role;
select pg_temp.act_as(null);
select pg_temp.expect_denied('select public.api_photo_upload_intent(1)', 'guest cannot start an upload');
reset role;

-- Commit ---------------------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'owner'));
select pg_temp.expect_denied(format('select public.photo_commit_upload(%L, %L)', (select id from up where name = 'a'), (select id from t where name = 'owner')),
  'clients cannot commit an unchecked file');
select pg_temp.expect_denied(format('select public.photo_discard_upload(%L, %L)', (select id from up where name = 'a'), (select id from t where name = 'owner')),
  'clients cannot call discard directly');
select pg_temp.check(public.api_photo_upload_key((select id from up where name = 'a')) -> 'storage' ->> 'key' = (select key from up where name = 'a'),
  'owner can look up their upload');
reset role;
select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check(public.api_photo_upload_key((select id from up where name = 'a')) -> 'error' ->> 'status' = '404',
  'another user cannot use someone else''s upload');
reset role;
select pg_temp.check(pg_temp.commit('a', 'viewer') -> 'error' ->> 'status' = '404', 'upload commits only for its owner');
reset role;
select pg_temp.check(pg_temp.commit('a', 'owner') -> 'data' -> 'participation' ->> 'ready' = 'true',
  'a committed photo makes the profile ready');
reset role;
select pg_temp.check((select review_status::text from profile_photos where owner_id = (select id from t where name = 'owner')) = 'pending',
  'a committed photo waits for review (SC-10)');
reset role;
select pg_temp.check(pg_temp.commit('a', 'owner') -> 'error' ->> 'status' = '404', 'an upload commits only once');
reset role;

select pg_temp.intent('owner', 2, 'b');
select pg_temp.intent('owner', 3, 'c');
select pg_temp.intent('owner', 1, 'a2');
reset role;
select pg_temp.commit('b', 'owner');
reset role;
select pg_temp.commit('c', 'owner');
reset role;
select pg_temp.check(pg_temp.commit('a2', 'owner') -> 'storage' -> 'remove_keys' = jsonb_build_array((select key from up where name = 'a')),
  'replacing slot 1 hands back the old file for removal');
reset role;
select pg_temp.check((select count(*) from profile_photos where owner_id = (select id from t where name = 'owner')) = 3,
  'still exactly three photos after a replacement');
select pg_temp.check((select array_agg(slot order by slot) from profile_photos where owner_id = (select id from t where name = 'owner')) = array[1, 2, 3]::smallint[],
  'there is no fourth slot');

-- Rate limit: 10 intents per hour (4 used above; rejected ones don't count).
select pg_temp.intent('owner', 1, 'r' || i) from generate_series(1, 6) i;
reset role;
select pg_temp.check(pg_temp.intent('owner', 1, 'over') -> 'error' ->> 'status' = '429', 'at most 10 uploads per hour');
reset role;

-- Expired uploads are cleaned up on the next intent.
update photo_uploads set created_at = now() - interval '2 hours', expires_at = now() - interval '1 minute'
where id in (select id from up where name like 'r%');
select pg_temp.check(pg_temp.intent('owner', 2, 'after') -> 'storage' -> 'remove_keys' @> to_jsonb((select key from up where name = 'r1')),
  'expired uploads are handed back for removal');
reset role;
select pg_temp.check(not exists (select 1 from photo_uploads where id in (select id from up where name like 'r%')),
  'expired uploads are forgotten');
select pg_temp.act_as((select id from t where name = 'owner'));
select pg_temp.check(public.api_photo_upload_key((select id from up where name = 'r1')) -> 'error' ->> 'status' = '404',
  'an expired upload cannot be finished');
reset role;

-- View access ---------------------------------------------------------------------------------------
create temp table ph as select slot, id from profile_photos where owner_id = (select id from t where name = 'owner');
grant select on ph to anon, authenticated;
update profile_photos set review_status = 'approved' where id in (select id from ph where slot <> 3);

select pg_temp.act_as((select id from t where name = 'owner'));
select pg_temp.check(public.api_photo_access((select id from ph where slot = 3)) -> 'storage' ->> 'key' is not null,
  'owner can view their pending photo');
reset role;
select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check(public.api_photo_access((select id from ph where slot = 1)) -> 'storage' ->> 'key' is not null,
  'member can view an approved photo');
select pg_temp.check(public.api_photo_access((select id from ph where slot = 3)) -> 'error' ->> 'status' = '404',
  'member cannot view a pending photo');
reset role;
select pg_temp.act_as((select id from t where name = 'blocked'));
select pg_temp.check(public.api_photo_access((select id from ph where slot = 1)) -> 'error' ->> 'status' = '404',
  'blocked member gets no new photo URLs');
reset role;
select pg_temp.act_as(null);
select pg_temp.expect_denied(format('select public.api_photo_access(%L)', (select id from ph where slot = 1)),
  'guest gets no photo URLs');
reset role;

-- Reorder and delete ------------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'owner'));
select pg_temp.check(public.api_photos_reorder(jsonb_build_array(
    (select id from ph where slot = 3), (select id from ph where slot = 1), (select id from ph where slot = 2)))
    -> 'data' -> 'photos' -> 0 ->> 'id' = (select id from ph where slot = 3)::text,
  'reorder moves the third photo to the first slot');
select pg_temp.check(public.api_photos_reorder(jsonb_build_array((select id from ph where slot = 1)))
    -> 'error' -> 'field_errors' ->> 'photo_ids' = 'mismatch', 'reorder must list every photo');
select pg_temp.check(public.api_photos_reorder('["not-a-uuid"]') -> 'error' ->> 'status' = '400', 'reorder validates IDs');
reset role;
select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check(public.api_photo_delete((select id from ph where slot = 1)) -> 'error' ->> 'status' = '404',
  'nobody else can delete your photo');
reset role;
select pg_temp.act_as((select id from t where name = 'owner'));
select pg_temp.check(public.api_photo_delete((select id from ph where slot = 1)) -> 'storage' -> 'remove_keys' -> 0 is not null,
  'delete hands back the file for removal');
select public.api_photo_delete((select id from ph where slot = 2));
select pg_temp.check(public.api_photo_delete((select id from ph where slot = 3)) -> 'data' -> 'participation' -> 'missing' ? 'approved_photo',
  'deleting the last approved photo is allowed and blocks joining again');
reset role;

rollback;
