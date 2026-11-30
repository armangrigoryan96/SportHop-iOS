-- SC-10 database tests: account deletion (request effects, worker steps, anonymous history).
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
create temp table e (name text primary key, id uuid);
grant select, insert on t, e to anon, authenticated, service_role;

create function pg_temp.u(name text) returns uuid language sql as $$ select id from t where t.name = $1 $$;
create function pg_temp.ev(name text) returns uuid language sql as $$ select id from e where e.name = $1 $$;
create function pg_temp.as_(name text) returns void language sql as $$ select pg_temp.act_as(pg_temp.u(name)) $$;
create function pg_temp.err(answer jsonb) returns text language sql as $$ select answer->'error'->>'code' $$;
create function pg_temp.at(hours numeric) returns text language sql as $$
  select to_char((now() + hours * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;
create function pg_temp.publish(name text, hours numeric) returns uuid language plpgsql as $$
declare id uuid;
begin
  id := (public.api_event_create(jsonb_build_object(
    'title', 'Football ' || name, 'description', 'Friendly five-a-side, all levels welcome.',
    'sport_id', 'football', 'city_id', 'tbilisi', 'auto_accept', false,  -- the host approves (ticket 21)
    'venue', jsonb_build_object('name', 'Vake Park pitch', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', pg_temp.at(hours), 'end_at', pg_temp.at(hours + 2), 'capacity', 8,
    'event_languages', jsonb_build_array('en'), 'payment_mode', 'free', 'price_minor', 0),
    gen_random_uuid())->'data'->>'id')::uuid;
  perform public.api_event_publish(id, null);
  insert into e values (name, id);
  return id;
end $$;
create function pg_temp.join_(who text, ev text) returns void language sql as $$
  select pg_temp.as_(who); select public.api_event_request(pg_temp.ev(ev), null);
  select pg_temp.as_('host'); select public.api_event_decision(pg_temp.ev(ev), pg_temp.u(who), 'accept', null);
$$;
create function pg_temp.say(who text, ev text, body text) returns uuid language sql as $$
  select pg_temp.as_(who); select (public.api_event_message_send(pg_temp.ev(ev), body, gen_random_uuid())->'data'->>'id')::uuid
$$;
create function pg_temp.status(who text, ev text) returns text language sql security definer as $$
  select status::text from public.event_memberships where user_id = pg_temp.u(who) and event_id = pg_temp.ev(ev) $$;
create function pg_temp.inbox(who text, ev text, kind text) returns bigint language sql security definer as $$
  select count(*) from public.notifications where owner_id = pg_temp.u(who) and event_id = pg_temp.ev(ev) and type = kind $$;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc10d.test'
from unnest(array['host', 'del', 'ann', 'bob']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc10d.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id;
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t;
insert into profile_photos (owner_id, storage_key, slot, review_status) select id, name || '/1', 1, 'approved' from t;

-- del hosts 'mine' (ann accepted, bob pending), a draft and a past event; joins host's 'theirs'.
select pg_temp.as_('host');
select pg_temp.publish('theirs', 30);
select pg_temp.as_('del');
select pg_temp.publish('mine', 30);
select pg_temp.publish('old', 40);
create temp table draft as select (public.api_event_create(jsonb_build_object('title', 'Draft game'), gen_random_uuid())->'data'->>'id')::uuid id;
reset role;
grant select on draft to authenticated, service_role;
select pg_temp.as_('ann'); select public.api_event_request(pg_temp.ev('mine'), null);
select pg_temp.as_('ann'); select public.api_event_request(pg_temp.ev('old'), null);
select pg_temp.as_('del'); select public.api_event_decision(pg_temp.ev('mine'), pg_temp.u('ann'), 'accept', null);
select pg_temp.as_('del'); select public.api_event_decision(pg_temp.ev('old'), pg_temp.u('ann'), 'accept', null);
select pg_temp.as_('bob'); select public.api_event_request(pg_temp.ev('mine'), null);
select pg_temp.as_('del'); select public.api_event_request(pg_temp.ev('theirs'), null);
select pg_temp.as_('host'); select public.api_event_decision(pg_temp.ev('theirs'), pg_temp.u('del'), 'accept', null);
create temp table msg as select pg_temp.say('del', 'old', 'my phone is 555-0100') id;
reset role;
grant select on msg to authenticated, service_role;
-- 'old' is already over.
update events set start_at = now() - interval '3 days', end_at = now() - interval '3 days' + interval '2 hours',
  status = 'completed' where id = pg_temp.ev('old');
insert into device_tokens (installation_id, owner_id, platform, token) values ('del-phone-1', pg_temp.u('del'), 'ios', 'tok');

-- Request ------------------------------------------------------------------------------------------
select pg_temp.check(not has_function_privilege('authenticated', 'public.account_deletion_request(uuid)', 'execute')
    and not has_function_privilege('authenticated', 'public.account_deletion_purge(uuid)', 'execute'),
  'members cannot call the deletion steps directly');
set local role service_role;
create temp table job as select (public.account_deletion_request(pg_temp.u('del'))->'data'->>'job_id')::uuid id;
reset role;
grant select on job to authenticated, service_role;
select pg_temp.check((select account_state::text from account_private where user_id = pg_temp.u('del')) = 'deletion_requested',
  'the account stops being active at once');
select pg_temp.as_('del');
select pg_temp.check(public.api_me()->'data'->>'account_state' = 'deletion_requested'
    and pg_temp.err(public.api_event_request(pg_temp.ev('theirs'), null)) = 'ACCOUNT_NOT_ACTIVE',
  'the account can do nothing while it is being deleted');
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(public.api_profile(pg_temp.u('del'))) = 'NOT_FOUND', 'the profile is hidden at once');
reset role;
select pg_temp.check((select status::text from events where id = pg_temp.ev('mine')) = 'cancelled'
    and pg_temp.inbox('ann', 'mine', 'event_cancelled') = 1 and pg_temp.inbox('bob', 'mine', 'event_cancelled') = 1
    and pg_temp.status('bob', 'mine') = 'expired',
  'upcoming hosted events are cancelled and everyone involved is told');
select pg_temp.check(not exists (select 1 from events where id = (select id from draft)), 'drafts are deleted');
select pg_temp.check(pg_temp.status('del', 'theirs') = 'left' and pg_temp.inbox('host', 'theirs', 'member_left') = 1,
  'upcoming places are given up and the host is told');
select pg_temp.check(not exists (select 1 from device_tokens where owner_id = pg_temp.u('del')), 'pushes stop at once');
select pg_temp.check(exists (select 1 from outbox where kind = 'account_deletion' and payload->>'job_id' = (select id from job)::text),
  'the worker gets a job');
set local role service_role;
select pg_temp.check((public.account_deletion_request(pg_temp.u('del'))->'data'->>'job_id')::uuid = (select id from job),
  'asking again returns the same job');
reset role;

-- Worker steps -------------------------------------------------------------------------------------
set local role service_role;
select pg_temp.check(public.account_deletion_prepare((select id from job))->'storage_keys' = '["del/1"]',
  'the worker learns which photo files to remove');
select public.account_deletion_purge((select id from job));
select public.account_deletion_purge((select id from job));
reset role;
select pg_temp.check((select body is null and removed_at is not null from messages where id = (select id from msg)),
  'messages become tombstones');
select pg_temp.check((select host_id from events where id = pg_temp.ev('old')) = public.deleted_member_id()
    and (select user_id from event_memberships where event_id = pg_temp.ev('old') and role = 'host') = public.deleted_member_id(),
  'past events keep their history under the anonymous host');
-- The worker deletes the auth user next; everything else that names the member goes with it.
delete from auth.users where id = pg_temp.u('del');
select pg_temp.check(not exists (select 1 from profiles where id = pg_temp.u('del'))
    and not exists (select 1 from event_memberships where user_id = pg_temp.u('del'))
    and not exists (select 1 from profile_photos where owner_id = pg_temp.u('del')),
  'no row names the member any more');
select pg_temp.as_('ann');
select pg_temp.check(public.api_event_detail(pg_temp.ev('old'))->'data'->'host'->>'display_name' = 'Deleted member',
  'members of a past event see "Deleted member" as host');
reset role;
set local role service_role;
select public.account_deletion_finish((select id from job), null);
select pg_temp.check(public.account_deletion_prepare((select id from job)) = '{"done": true}', 'a finished job stays finished');
reset role;
select pg_temp.check((select state::text from deletion_jobs where id = (select id from job)) = 'done', 'the job is done');

rollback;
