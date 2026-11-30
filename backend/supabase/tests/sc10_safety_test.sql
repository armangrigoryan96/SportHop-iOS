-- SC-10 database tests: reports (validation, duplicates, rate limit, privacy) and blocks
-- (shared events, host effects, settings list).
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
create function pg_temp.evidence(rid uuid) returns jsonb language sql security definer as $$
  select evidence from public.reports where id = rid $$;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc10.test'
from unnest(array['host', 'ann', 'bob', 'cat', 'dan', 'stranger']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc10.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id;
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t;
insert into profile_photos (owner_id, storage_key, slot, review_status) select id, name || '/1', 1, 'approved' from t;

select pg_temp.as_('host');
select pg_temp.publish('game', 30);
select pg_temp.publish('later', 60);
select pg_temp.join_('ann', 'game');
select pg_temp.join_('bob', 'game');
select pg_temp.join_('cat', 'game');
select pg_temp.join_('cat', 'later');
select pg_temp.as_('dan');
select public.api_event_request(pg_temp.ev('later'), null);
reset role;

-- Reports -----------------------------------------------------------------------------------------
create temp table msg as select pg_temp.say('bob', 'game', 'buy cheap followers here') id;
reset role;
grant select on msg to authenticated;
select pg_temp.as_('ann');
create temp table rep as select (public.api_report_create('message', (select id from msg), 'spam', ' ads ')->'data') r;
reset role;
grant select on rep to authenticated;
select pg_temp.as_('ann');
select pg_temp.check((select r->>'state' from rep) = 'open' and (select r->>'reason' from rep) = 'spam'
    and (select r ? 'evidence' from rep) is false, 'a report is acknowledged without its evidence');
select pg_temp.check(public.api_report_create('message', (select id from msg), 'harassment', null)->'data'->>'id'
    = (select r->>'id' from rep), 'reporting the same message again returns the open case');
select pg_temp.check(pg_temp.err(public.api_report_create('message', (select id from msg), 'rude', null)) = 'VALIDATION'
    and pg_temp.err(public.api_report_create('robot', (select id from msg), 'spam', null)) = 'VALIDATION'
    and pg_temp.err(public.api_report_create('user', pg_temp.u('bob'), 'other', repeat('x', 1001))) = 'VALIDATION',
  'unknown reasons, targets and long explanations are rejected');
select pg_temp.check(pg_temp.err(public.api_report_create('user', pg_temp.u('ann'), 'spam', null)) = 'NOT_FOUND'
    and pg_temp.err(public.api_report_create('event', gen_random_uuid(), 'spam', null)) = 'NOT_FOUND',
  'members cannot report themselves or things that do not exist');
select pg_temp.as_('stranger');
select pg_temp.check(pg_temp.err(public.api_report_create('message', (select id from msg), 'spam', null)) = 'NOT_FOUND',
  'a message can only be reported by someone who can read the chat');
select pg_temp.check(public.api_me_reports()->'data' = '[]', 'members never see other people''s reports');
reset role;
select pg_temp.check(pg_temp.evidence((select (r->>'id')::uuid from rep))->>'body' = 'buy cheap followers here',
  'the evidence keeps what the reporter saw');

select pg_temp.as_('ann');
select public.api_report_create('user', pg_temp.u('bob'), 'harassment', null);
select public.api_report_create('user', pg_temp.u('cat'), 'harassment', null);
select public.api_report_create('user', pg_temp.u('host'), 'harassment', null);
select public.api_report_create('event', pg_temp.ev('later'), 'misleading_event', null);
select pg_temp.check(pg_temp.err(public.api_report_create('user', pg_temp.u('dan'), 'spam', null)) = 'RATE_LIMITED',
  'five reports an hour');
select pg_temp.check(jsonb_array_length(public.api_me_reports()->'data') = 5, 'own reports are listed with their status');
reset role;
select pg_temp.check(not has_function_privilege('anon', 'public.api_report_create(text, uuid, text, text)', 'execute')
    and not has_function_privilege('anon', 'public.api_block(uuid)', 'execute'),
  'guests cannot report or block');

-- Blocks ------------------------------------------------------------------------------------------
-- Two participants: both stay, the blocker is told someone blocked is there.
select pg_temp.as_('ann');
select pg_temp.check((public.api_block(pg_temp.u('bob'))->'data'->>'left_events')::int = 0, 'blocking a co-participant');
select pg_temp.check(pg_temp.status('ann', 'game') = 'accepted' and pg_temp.status('bob', 'game') = 'accepted',
  'neither participant is removed from a shared event');
select pg_temp.check((public.api_event_detail(pg_temp.ev('game'))->'data'->'viewer'->>'blocked_member_present')::boolean
    and not (public.api_event_detail(pg_temp.ev('game'))->'data'->'roster') @> jsonb_build_array(jsonb_build_object('user_id', pg_temp.u('bob'))),
  'the event says a blocked member is here and hides them from the roster');
select pg_temp.check(pg_temp.err(public.api_profile(pg_temp.u('bob'))) = 'NOT_FOUND', 'the blocked profile is hidden');
select pg_temp.check(public.api_block(pg_temp.u('bob'))->'data'->>'blocked' = 'true', 'blocking twice is fine');
select pg_temp.check(public.api_me_blocks()->'data'->0->>'display_name' = 'Bob Person', 'the settings list shows the name');
select pg_temp.as_('bob');
select pg_temp.check((public.api_event_detail(pg_temp.ev('game'))->'data'->'viewer'->>'blocked_member_present')::boolean
    and pg_temp.err(public.api_profile(pg_temp.u('ann'))) = 'NOT_FOUND', 'it works both ways');
select pg_temp.as_('ann');
select public.api_unblock(pg_temp.u('bob'));
select pg_temp.check(public.api_me_blocks()->'data' = '[]'
    and not (public.api_event_detail(pg_temp.ev('game'))->'data'->'viewer'->>'blocked_member_present')::boolean,
  'unblocking restores everything');

-- A participant blocks the host: they leave the host's upcoming events.
select pg_temp.as_('cat');
select pg_temp.check((public.api_block(pg_temp.u('host'))->'data'->>'left_events')::int = 2, 'blocking a host');
select pg_temp.check(pg_temp.status('cat', 'game') = 'left' and pg_temp.status('cat', 'later') = 'left',
  'the member left both of the host''s upcoming events');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('later'), null)) = 'NOT_FOUND',
  'and cannot request them again while blocked');
select public.api_unblock(pg_temp.u('host'));

-- The host blocks a member: they are removed, including open requests.
select pg_temp.as_('host');
select public.api_block(pg_temp.u('dan'));
select pg_temp.check(pg_temp.status('dan', 'later') = 'removed', 'the host''s block removes an open request');
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('later'), pg_temp.u('dan'), 'accept', null)) is not null,
  'the host cannot admit a blocked member');
select pg_temp.as_('dan');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('later'), null)) = 'NOT_FOUND',
  'the blocked member cannot request the host''s events');
select pg_temp.check(pg_temp.err(public.api_block(pg_temp.u('dan'))) = 'NOT_FOUND', 'members cannot block themselves');
reset role;

rollback;
