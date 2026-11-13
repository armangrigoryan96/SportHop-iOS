-- SC-10 database tests: release metrics. Compares before/after its own fixtures, so it also passes
-- on a project that already has data. Plain SQL: run with scripts/test-db.sh. Everything is rolled back.
\set ON_ERROR_STOP on
\o /dev/null
begin;

create function pg_temp.check(ok boolean, what text) returns void language plpgsql as $$
begin
  if ok is not true then raise exception 'FAILED: %', what; end if;
  raise notice 'ok - %', what;
end $$;

create function pg_temp.act_as(uid uuid, aal text default 'aal1') returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(uid::text, ''), true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', uid, 'aal', aal)::text, true);
  if uid is null then set local role anon; else set local role authenticated; end if;
end $$;

create temp table t (name text primary key, id uuid);
create temp table m (name text primary key, data jsonb);
grant select, insert on t, m to anon, authenticated, service_role;
create function pg_temp.u(name text) returns uuid language sql as $$ select id from t where t.name = $1 $$;
create function pg_temp.diff(path text[]) returns numeric language sql as $$
  select coalesce((select (data #>> path)::numeric from m where name = 'after'), 0)
    - coalesce((select (data #>> path)::numeric from m where name = 'before'), 0) $$;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- The moderator first (the "before" snapshot needs one), then real-looking members and a demo account.
create function pg_temp.activate() returns void language sql as $$
  update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
    terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
    guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
  where user_id in (select id from t where name <> 'newbie') and account_state <> 'active' $$;
insert into auth.users (id, email) values (gen_random_uuid(), 'mod@metrics.example.com');
insert into t select 'mod', id from auth.users where email = 'mod@metrics.example.com';
insert into staff_roles (user_id, role) values (pg_temp.u('mod'), 'moderator');
select pg_temp.activate();

select pg_temp.act_as(pg_temp.u('mod'), 'aal2');
insert into m select 'before', public.api_admin_metrics(30)->'data';
reset role;

insert into auth.users (id, email)
select gen_random_uuid(), name || case when name = 'demo' then '@demo.sporthop.test' else '@metrics.example.com' end
from unnest(array['host', 'ann', 'bob', 'newbie', 'demo']) name;
insert into t select split_part(email, '@', 1), id from auth.users
where email ~ '^(host|ann|bob|newbie)@metrics\.example\.com$' or email = 'demo@demo.sporthop.test';
select pg_temp.activate();

update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id and t.name <> 'newbie';
insert into profile_photos (owner_id, storage_key, slot, review_status) select id, name || '/1', 1, 'pending' from t;

-- A finished event: ann attended, bob unmarked, demo attended (left out of the numbers).
insert into events (host_id, title, description, sport_id, city_id, venue_name, location, start_at, end_at,
  timezone, capacity, event_languages, currency, status, published_at)
values (pg_temp.u('host'), 'Old game', 'A game that already happened.', 'football', 'tbilisi', 'Vake pitch',
  'SRID=4326;POINT(44.75 41.71)', now() - interval '3 days', now() - interval '3 days' + interval '2 hours',
  'Asia/Tbilisi', 8, '{en}', 'GEL', 'completed', now() - interval '5 days');
insert into event_memberships (event_id, user_id, role, status, attendance, requested_at, decided_at)
select e.id, t.id, 'participant', 'accepted',
  case t.name when 'bob' then 'unknown' else 'attended' end::attendance_status,
  now() - interval '4 days 6 hours', now() - interval '4 days'
from events e, t where e.title = 'Old game' and t.name in ('ann', 'bob', 'demo');

insert into t select 'ann_photo', id from profile_photos where owner_id = pg_temp.u('ann');
select pg_temp.act_as(pg_temp.u('mod'), 'aal2');
select public.api_admin_photo_review(pg_temp.u('ann_photo'), 'approve', null, null);
insert into m select 'after', public.api_admin_metrics(30)->'data';

select pg_temp.check(pg_temp.diff('{signups,started}') = 4 and pg_temp.diff('{signups,completed}') = 4,
  'signups count new accounts and finished onboarding (the moderator finishes too), without the demo account');
select pg_temp.check(pg_temp.diff('{attendance,players}') = 2 and pg_temp.diff('{attendance,attended}') = 1
    and pg_temp.diff('{attendance,unknown}') = 1 and pg_temp.diff('{attendance,no_show}') = 0,
  'attendance keeps unknown apart from no-show and leaves test accounts out');
select pg_temp.check(pg_temp.diff('{requests,accepted}') = 2, 'accepted requests are counted');
select pg_temp.check(pg_temp.diff('{photo_approval_hours,count}') = 1 and pg_temp.diff('{moderation,pending_photos}') = 5,
  'photo approvals and the photo queue are counted');
select pg_temp.check((select data ? 'outbox' and data ? 'repeat_30d' and data ? 'messages' from m where name = 'after'),
  'backlog, repeat and message numbers are present');
select pg_temp.check(public.api_admin_metrics(0)->'error'->>'code' = 'VALIDATION', 'the window is 1 to 365 days');
select pg_temp.act_as(pg_temp.u('ann'), 'aal2');
select pg_temp.check(public.api_admin_metrics(30)->'error'->>'code' = 'FORBIDDEN', 'members cannot read metrics');
reset role;

rollback;
