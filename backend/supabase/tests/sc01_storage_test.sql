-- SC-01 acceptance 2, storage part: guests and members can't reach files directly. Run with
-- scripts/test-db.sh or against a real project (see RUNBOOK.md). Everything is rolled back.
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

-- A client's write must fail with permission denied or an RLS violation (both are 42501).
create function pg_temp.expect_denied(statement text, what text) returns void language plpgsql as $$
begin
  execute statement;
  raise exception 'FAILED: % (statement was allowed)', what;
exception when insufficient_privilege then
  raise notice 'ok - %', what;
end $$;

grant execute on all functions in schema pg_temp to anon, authenticated;

select pg_temp.check(
  (select not public from storage.buckets where id = 'profile-photos'),
  'profile photos bucket is private');
select pg_temp.check(
  not exists (select 1 from storage.buckets where public),
  'no bucket is public');
select pg_temp.check(
  (select file_size_limit from storage.buckets where id = 'profile-photos') = 10485760,
  'bucket rejects files over 10 MB');
select pg_temp.check(
  (select allowed_mime_types from storage.buckets where id = 'profile-photos')
    = array['image/jpeg', 'image/png', 'image/heic', 'image/webp'],
  'bucket accepts only the allowed image types');
select pg_temp.check(
  (select relrowsecurity from pg_class where oid = 'storage.objects'::regclass),
  'storage objects have RLS on');
select pg_temp.check(
  not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects'),
  'storage objects have no client policies');
select pg_temp.check(
  not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'buckets'),
  'storage buckets have no client policies');

create temp table u (id uuid);
grant select on u to anon, authenticated;
insert into u values (gen_random_uuid());
insert into storage.objects (bucket_id, name)
select 'profile-photos', id::text || '/photo.jpg' from u;

-- Guest, then a signed-in member who owns the folder.
select pg_temp.act_as(null);
select pg_temp.check((select count(*) from storage.objects) = 0, 'guest sees no files');
select pg_temp.check((select count(*) from storage.buckets) = 0, 'guest sees no buckets');
select pg_temp.expect_denied(
  'insert into storage.objects (bucket_id, name) values (''profile-photos'', ''guest.jpg'')',
  'guest cannot upload');
reset role;

select pg_temp.act_as((select id from u));
select pg_temp.check((select count(*) from storage.objects) = 0, 'member sees no files directly, not even their own');
select pg_temp.expect_denied(
  format('insert into storage.objects (bucket_id, name) values (''profile-photos'', %L)', (select id from u)::text || '/mine.jpg'),
  'member cannot upload directly');
select pg_temp.expect_denied(
  'insert into storage.buckets (id, name, public) values (''leak'', ''leak'', true)',
  'member cannot create a public bucket');
update storage.objects set name = 'moved.jpg' where bucket_id = 'profile-photos';
-- Real Supabase raises on direct deletes; either way the check below confirms the file stays.
do $$
begin
  delete from storage.objects where bucket_id = 'profile-photos';
exception when others then
  null;
end $$;
update storage.buckets set public = true where id = 'profile-photos';
reset role;
select pg_temp.check(
  (select count(*) from storage.objects where bucket_id = 'profile-photos' and name = (select id::text || '/photo.jpg' from u)) = 1,
  'member cannot rename or delete files directly');
select pg_temp.check(
  (select not public from storage.buckets where id = 'profile-photos'),
  'member cannot make the bucket public');

rollback;
