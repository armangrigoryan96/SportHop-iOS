-- SC-06 database tests: requests, waitlist, decisions, leaving, private access and payment
-- records. Plain SQL (no pgTAP): run with scripts/test-db.sh. Everything is rolled back.
-- Concurrent approvals are checked separately by scripts/test-db.sh (sc06_concurrency).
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

create temp table t (name text primary key, id uuid);
create temp table e (name text primary key, id uuid);
grant select, insert on t, e to anon, authenticated;
grant select on events, event_memberships, chat_reads, notifications, outbox, payment_records, audit_logs
  to anon, authenticated;
alter table events disable row level security;
alter table event_memberships disable row level security;
alter table chat_reads disable row level security;
alter table notifications disable row level security;
alter table outbox disable row level security;
alter table payment_records disable row level security;
alter table audit_logs disable row level security;

create function pg_temp.u(name text) returns uuid language sql as $$ select id from t where t.name = $1 $$;
create function pg_temp.ev(name text) returns uuid language sql as $$ select id from e where e.name = $1 $$;
create function pg_temp.as_(name text) returns void language sql as $$ select pg_temp.act_as(pg_temp.u(name)) $$;
create function pg_temp.err(answer jsonb) returns text language sql as $$ select answer->'error'->>'code' $$;
create function pg_temp.st(answer jsonb) returns text language sql as $$ select answer->'data'->>'status' $$;
create function pg_temp.at(hours numeric) returns text language sql as $$
  select to_char((now() + hours * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;
-- Creates and publishes an event as the current user.
create function pg_temp.publish(name text, extra jsonb default '{}') returns uuid language plpgsql as $$
declare id uuid;
begin
  id := (public.api_event_create(jsonb_build_object(
    'title', 'Sunday football', 'description', 'Friendly five-a-side, all levels welcome.',
    'sport_id', 'football', 'city_id', 'tbilisi', 'auto_accept', false,  -- the host approves (ticket 21)
    'venue', jsonb_build_object('name', 'Vake Park pitch', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', pg_temp.at(48), 'end_at', pg_temp.at(50), 'capacity', 3,
    'event_languages', jsonb_build_array('en'), 'payment_mode', 'pay_organizer', 'price_minor', 1500,
    'payment_instructions', 'Send 15 GEL to the host', 'external_group_url', 'https://t.me/+AbCdEf123') || extra,
    gen_random_uuid())->'data'->>'id')::uuid;
  perform public.api_event_publish(id, null);
  insert into e values (name, id);
  return id;
end $$;
create function pg_temp.notes(owner text, kind text) returns bigint language sql as $$
  select count(*) from notifications where owner_id = pg_temp.u(owner) and type = kind
$$;
create function pg_temp.accepted(ev uuid) returns bigint language sql as $$
  select count(*) from event_memberships where event_id = ev and status = 'accepted'
$$;
grant execute on all functions in schema pg_temp to anon, authenticated;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc06.test' from unnest(array[
  'host', 'ann', 'bob', 'cat', 'dan', 'eve', 'unready', 'suspended', 'blocker']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc06.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update account_private set account_state = 'suspended' where user_id = pg_temp.u('suspended');
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete',
  about = 'Weekend player, ' || t.name
from t where p.id = t.id;
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t where name <> 'unready';
insert into profile_photos (owner_id, storage_key, slot, review_status)
select id, name || '/1', 1, 'approved' from t;
insert into blocks values (pg_temp.u('blocker'), pg_temp.u('host'));

select pg_temp.as_('host');
select pg_temp.publish('paid');                                         -- capacity 3: host + 2
select pg_temp.publish('free', '{"payment_mode": "free", "price_minor": 0, "capacity": 2}');
select pg_temp.publish('wait', '{"payment_mode": "free", "price_minor": 0, "capacity": 2, "waitlist_enabled": true}');

-- Who may request ---------------------------------------------------------------------------------
select pg_temp.act_as(null);
select pg_temp.check(not has_function_privilege('anon', 'public.api_event_request(uuid, text)', 'EXECUTE'),
  'guests cannot request');
select pg_temp.as_('unready');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('paid'), null)) = 'PROFILE_INCOMPLETE',
  'incomplete profiles cannot request');
select pg_temp.as_('suspended');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('paid'), null)) = 'ACCOUNT_NOT_ACTIVE',
  'suspended members cannot request');
select pg_temp.as_('blocker');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('paid'), null)) = 'NOT_FOUND',
  'a block hides the event from requests');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('paid'), null)) = 'IS_HOST', 'hosts do not request');

select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('paid'), repeat('x', 301))) = 'VALIDATION',
  'introduction up to 300 characters');
select pg_temp.check(pg_temp.st(public.api_event_request(pg_temp.ev('paid'), ' Hi, I play weekly ')) = 'pending',
  'a request with a place left is pending');
select pg_temp.check((select request_note from event_memberships where event_id = pg_temp.ev('paid') and user_id = pg_temp.u('ann'))
  = 'Hi, I play weekly', 'the note is trimmed and saved');
select pg_temp.check(pg_temp.st(public.api_event_request(pg_temp.ev('paid'), 'again')) = 'pending'
    and (select count(*) from event_memberships where event_id = pg_temp.ev('paid') and user_id = pg_temp.u('ann')) = 1
    and pg_temp.notes('host', 'join_request') = 1,
  'a duplicate request returns the existing one without a second notification');
select pg_temp.check(public.api_event_detail(pg_temp.ev('paid'))->'data'->>'private' is null
    and public.api_event_detail(pg_temp.ev('paid'))->'data'->'viewer'->>'action' = 'pending',
  'pending members see no private block');
select pg_temp.check(pg_temp.err(public.api_event_private(pg_temp.ev('paid'))) = 'NOT_FOUND'
    and pg_temp.err(public.api_event_messages(pg_temp.ev('paid'))) = 'NOT_FOUND'
    and pg_temp.err(public.api_event_payments(pg_temp.ev('paid'))) = 'NOT_FOUND',
  'pending members cannot read chat, instructions or payments');
select pg_temp.check(pg_temp.err(public.api_event_requests(pg_temp.ev('paid'))) = 'NOT_FOUND',
  'only the host lists requests');

select pg_temp.as_('bob');  select public.api_event_request(pg_temp.ev('paid'), null);
select pg_temp.as_('cat');  select public.api_event_request(pg_temp.ev('paid'), null);
select pg_temp.as_('dan');  select public.api_event_request(pg_temp.ev('paid'), null);
select pg_temp.check((select count(*) from event_memberships where event_id = pg_temp.ev('paid') and status = 'pending') = 4,
  'pending requests may exceed the places left');

-- Host request list -------------------------------------------------------------------------------
select pg_temp.as_('host');
select pg_temp.check((select jsonb_array_length(public.api_event_requests(pg_temp.ev('paid'))->'data'->'requests')) = 4
    and (select r->>'display_name' = 'Ann Person' and r->>'request_note' = 'Hi, I play weekly'
           and r->>'photo_id' is not null and r->>'about_preview' = 'Weekend player, ann'
           and r->'sports' = '["football"]' and r->'languages' = '["en"]'
         from jsonb_array_elements(public.api_event_requests(pg_temp.ev('paid'))->'data'->'requests') r
         where r->>'user_id' = pg_temp.u('ann')::text),
  'the host sees name, photo, about preview, sports, languages and note');
select pg_temp.check(public.api_event_detail(pg_temp.ev('paid'))->'data'->'viewer'->>'request_count' = '4',
  'the host sees how many requests are open');

-- Decisions ---------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('ann'), 'maybe', null)) = 'VALIDATION',
  'unknown decisions are refused');
select pg_temp.check(pg_temp.st(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('ann'), 'accept', null)) = 'accepted',
  'accept');
select pg_temp.check(pg_temp.st(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('ann'), 'accept', null)) = 'accepted'
    and pg_temp.notes('ann', 'request_accepted') = 1,
  'accepting again changes nothing and notifies once');
select pg_temp.check((select status from payment_records where event_id = pg_temp.ev('paid') and participant_id = pg_temp.u('ann'))
  = 'unconfirmed', 'paid events start an unconfirmed payment record');
select pg_temp.check(exists (select 1 from chat_reads where event_id = pg_temp.ev('paid') and user_id = pg_temp.u('ann')),
  'accepted members get the chat');
select pg_temp.check(pg_temp.st(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('bob'), 'accept', null)) = 'accepted',
  'accept the last place');
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('cat'), 'accept', null)) = 'EVENT_FULL'
    and public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('cat'), 'accept', null)->'error'->'field_errors'->>'participant_count' = '3',
  'no overbooking; the error carries refreshed counts');
select pg_temp.check((select status from event_memberships where event_id = pg_temp.ev('paid') and user_id = pg_temp.u('cat')) = 'pending',
  'a refused admission keeps the request pending');
select pg_temp.check(pg_temp.st(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('dan'), 'decline', null)) = 'declined'
    and pg_temp.notes('dan', 'request_declined') = 1, 'decline');
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('dan'), 'accept', null)) = 'NOT_A_REQUEST',
  'a declined request cannot be accepted');
select pg_temp.check(not exists (select 1 from payment_records where event_id = pg_temp.ev('paid') and participant_id = pg_temp.u('dan')),
  'declined requests have no payment record');
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('host'), 'remove', 'x')) = 'NOT_FOUND',
  'the host is not a decision target');
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('cat'), 'accept', null)) = 'NOT_FOUND',
  'members cannot decide');
select pg_temp.as_('dan');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('paid'), null)) = 'REQUEST_NOT_ALLOWED'
    and public.api_event_detail(pg_temp.ev('paid'))->'data'->'viewer'->>'action' = 'unavailable',
  'declined members cannot request again');

-- Accepted members --------------------------------------------------------------------------------
select pg_temp.as_('ann');
select pg_temp.check(public.api_event_detail(pg_temp.ev('paid'))->'data'->'private'->>'payment_instructions' = 'Send 15 GEL to the host'
    and public.api_event_detail(pg_temp.ev('paid'))->'data'->'private'->>'external_group_url' = 'https://t.me/+AbCdEf123'
    and public.api_event_detail(pg_temp.ev('paid'))->'data'->'viewer'->>'payment_status' = 'unconfirmed',
  'accepted members see instructions, the group link and their payment status');
select pg_temp.check(jsonb_array_length(public.api_event_payments(pg_temp.ev('paid'))->'data') = 1
    and public.api_event_payments(pg_temp.ev('paid'))->'data'->0->>'user_id' = pg_temp.u('ann')::text,
  'a participant sees only their own payment record');
select pg_temp.check(pg_temp.err(public.api_event_payment_update(pg_temp.ev('paid'), pg_temp.u('bob'), 'participant_reported')) = 'NOT_FOUND',
  'nobody marks someone else paid');
select pg_temp.check(pg_temp.err(public.api_event_payment_update(pg_temp.ev('paid'), pg_temp.u('ann'), 'host_confirmed')) = 'VALIDATION',
  'participants cannot confirm');
select pg_temp.check(pg_temp.st(public.api_event_payment_update(pg_temp.ev('paid'), pg_temp.u('ann'), 'participant_reported')) = 'participant_reported'
    and pg_temp.notes('host', 'payment_reported') = 1, 'I''ve paid');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.st(public.api_event_payment_update(pg_temp.ev('paid'), pg_temp.u('ann'), 'host_confirmed')) = 'host_confirmed'
    and pg_temp.notes('ann', 'payment_updated') = 1, 'the host confirms');
select pg_temp.check((select updated_by = pg_temp.u('host') and updated_at is not null from payment_records
    where event_id = pg_temp.ev('paid') and participant_id = pg_temp.u('ann'))
    and exists (select 1 from audit_logs where action = 'payment.host_confirmed' and actor_id = pg_temp.u('host')),
  'actor and time are recorded and audited');
select pg_temp.check(pg_temp.err(public.api_event_payment_update(pg_temp.ev('paid'), pg_temp.u('ann'), 'participant_reported')) = 'VALIDATION',
  'the host cannot claim a self-report');
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(public.api_event_payment_update(pg_temp.ev('paid'), pg_temp.u('ann'), 'participant_reported')) = 'PAYMENT_CONFIRMED',
  'a participant cannot overwrite the host''s confirmation');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.st(public.api_event_payment_update(pg_temp.ev('paid'), pg_temp.u('ann'), 'unconfirmed')) = 'unconfirmed'
    and pg_temp.notes('ann', 'payment_updated') = 2, 'the host corrects back to unconfirmed and the member hears it');
select public.api_event_payment_update(pg_temp.ev('paid'), pg_temp.u('ann'), 'host_confirmed');
select pg_temp.check((select bool_and(i ? 'display_name' and i ? 'membership_status')
    and count(*) = 2 from jsonb_array_elements(public.api_event_payments(pg_temp.ev('paid'))->'data') i),
  'the host sees every payment record');
select pg_temp.check((select attendance from event_memberships where event_id = pg_temp.ev('paid') and user_id = pg_temp.u('ann'))
  = 'unknown', 'payment never changes attendance');

-- Leaving and removal -----------------------------------------------------------------------------
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.st(public.api_event_leave(pg_temp.ev('paid'))) = 'left', 'leave an accepted place');
select pg_temp.check(pg_temp.st(public.api_event_leave(pg_temp.ev('paid'))) = 'left'
    and pg_temp.notes('host', 'member_left') = 1, 'leaving again changes nothing and notifies once');
select pg_temp.check(pg_temp.accepted(pg_temp.ev('paid')) = 2, 'the place is released once');
select pg_temp.check(pg_temp.err(public.api_event_private(pg_temp.ev('paid'))) = 'NOT_FOUND'
    and pg_temp.err(public.api_event_messages(pg_temp.ev('paid'))) = 'NOT_FOUND'
    and public.api_event_detail(pg_temp.ev('paid'))->'data'->>'private' is null,
  'leaving revokes chat and private details at once');
select pg_temp.check(public.api_event_detail(pg_temp.ev('paid'))->'data'->'viewer'->>'payment_status' = 'host_confirmed'
    and (select status from payment_records where event_id = pg_temp.ev('paid') and participant_id = pg_temp.u('ann')) = 'host_confirmed',
  'a left member still sees their own payment status; it is not reset');
select pg_temp.check(pg_temp.err(public.api_event_payment_update(pg_temp.ev('paid'), pg_temp.u('ann'), 'participant_reported')) is not null,
  'a left member cannot change their record');
select pg_temp.check(pg_temp.st(public.api_event_request(pg_temp.ev('paid'), 'Back again')) = 'pending',
  'a member who left may request again before the start');

select pg_temp.as_('host');
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('bob'), 'remove', '  ')) = 'VALIDATION',
  'removal needs a short reason');
select pg_temp.check(pg_temp.st(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('bob'), 'remove', 'Did not show up last time')) = 'removed'
    and pg_temp.st(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('bob'), 'remove', 'again')) = 'removed'
    and pg_temp.notes('bob', 'member_removed') = 1 and pg_temp.accepted(pg_temp.ev('paid')) = 1,
  'remove releases one place and notifies once');
select pg_temp.as_('bob');
select pg_temp.check(pg_temp.err(public.api_event_private(pg_temp.ev('paid'))) = 'NOT_FOUND'
    and pg_temp.err(public.api_event_request(pg_temp.ev('paid'), null)) = 'REQUEST_NOT_ALLOWED'
    and public.api_event_detail(pg_temp.ev('paid'))::text not like '%Did not show up%',
  'removed members lose access, cannot return and never see the reason');

-- Free events and the waitlist --------------------------------------------------------------------
select pg_temp.as_('ann');
select public.api_event_request(pg_temp.ev('free'), null);
select pg_temp.as_('host');
select public.api_event_decision(pg_temp.ev('free'), pg_temp.u('ann'), 'accept', null);
select pg_temp.check(not exists (select 1 from payment_records where event_id = pg_temp.ev('free'))
    and public.api_event_payments(pg_temp.ev('free'))->'data' = '[]', 'free events have no payment records');
select pg_temp.as_('cat');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('free'), null)) = 'EVENT_FULL',
  'a full event without a waitlist refuses requests');

select pg_temp.as_('ann');
select public.api_event_request(pg_temp.ev('wait'), null);
select pg_temp.as_('host');
select public.api_event_decision(pg_temp.ev('wait'), pg_temp.u('ann'), 'accept', null);
select pg_temp.as_('cat');
select pg_temp.check(pg_temp.st(public.api_event_request(pg_temp.ev('wait'), null)) = 'waitlisted', 'full event: waitlisted');
select pg_temp.as_('dan');
select pg_temp.check(pg_temp.st(public.api_event_request(pg_temp.ev('wait'), null)) = 'waitlisted', 'second on the waitlist');
reset role;  -- one transaction shares now(); make Dan's request the later one
update event_memberships set requested_at = requested_at + interval '1 second'
where event_id = pg_temp.ev('wait') and user_id = pg_temp.u('dan');
select pg_temp.as_('host');
select pg_temp.check((select array_agg(r->>'user_id' order by n) from jsonb_array_elements(
    public.api_event_requests(pg_temp.ev('wait'))->'data'->'requests') with ordinality x(r, n))
  = array[pg_temp.u('cat')::text, pg_temp.u('dan')::text], 'waitlist oldest first');
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('wait'), pg_temp.u('cat'), 'accept', null)) = 'EVENT_FULL',
  'the waitlist waits for a place');
select pg_temp.as_('ann');
select public.api_event_leave(pg_temp.ev('wait'));
select pg_temp.check(pg_temp.notes('host', 'waitlist_place_open') = 1
    and (select status from event_memberships where event_id = pg_temp.ev('wait') and user_id = pg_temp.u('cat')) = 'waitlisted',
  'a freed place tells the host, nobody is admitted automatically');
select pg_temp.as_('dan');
select pg_temp.check(pg_temp.st(public.api_event_leave(pg_temp.ev('wait'))) = 'left', 'leave the waitlist');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.st(public.api_event_decision(pg_temp.ev('wait'), pg_temp.u('cat'), 'accept', null)) = 'accepted',
  'the host admits from the waitlist');
select pg_temp.check(pg_temp.err(public.api_event_leave(pg_temp.ev('wait'))) = 'IS_HOST', 'hosts cancel instead of leaving');

-- My upcoming events ------------------------------------------------------------------------------
select pg_temp.as_('cat');
select pg_temp.check((select jsonb_object_agg(i->>'id', i->>'membership_status')
    from jsonb_array_elements(public.api_me_events('upcoming')->'data') i)
  = jsonb_build_object(pg_temp.ev('paid'), 'pending', pg_temp.ev('wait'), 'accepted'),
  'Upcoming lists open requests and accepted places');
select pg_temp.as_('dan');
select pg_temp.check(public.api_me_events('upcoming')->'data' = '[]', 'declined and left events are not listed');

-- Suspended and blocked members at admission ------------------------------------------------------
select pg_temp.as_('eve');
select public.api_event_request(pg_temp.ev('paid'), null);
reset role;
update account_private set account_state = 'suspended' where user_id = pg_temp.u('eve');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('eve'), 'accept', null)) = 'MEMBER_UNAVAILABLE',
  'a member suspended after requesting cannot be admitted');

-- Instant joining (ticket 21) --------------------------------------------------------------------
select pg_temp.as_('host');
select pg_temp.check(pg_temp.err(public.api_event_create('{"auto_accept": "yes"}', gen_random_uuid())) = 'VALIDATION',
  'the setting must be a boolean');
select pg_temp.check((public.api_event_create('{"title": "New draft"}', gen_random_uuid())->'data'->>'auto_accept')::boolean,
  'a new event lets people join at once by default');
select pg_temp.publish('auto', '{"capacity": 2, "auto_accept": true}');  -- paid, host + 1
select pg_temp.check((public.api_event_detail(pg_temp.ev('auto'))->'data'->>'auto_accept')::boolean,
  'the event says people join at once');
select pg_temp.as_('dan');
create temp table joined as select public.api_event_request(pg_temp.ev('auto'), null) answer;
select pg_temp.check((select pg_temp.st(answer) from joined) = 'accepted'
    and exists (select 1 from chat_reads where event_id = pg_temp.ev('auto') and user_id = pg_temp.u('dan'))
    and exists (select 1 from payment_records where event_id = pg_temp.ev('auto') and participant_id = pg_temp.u('dan'))
    and pg_temp.notes('host', 'member_joined') = 1 and pg_temp.notes('dan', 'request_accepted') = 0,
  'a free place is taken at once: chat, payment record, and the host is told');
select pg_temp.check(pg_temp.st(public.api_event_request(pg_temp.ev('auto'), null)) = 'accepted',
  'asking again changes nothing');
select pg_temp.check(pg_temp.notes('host', 'member_joined') = 1, 'and tells the host only once');
select pg_temp.as_('bob');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('auto'), null)) = 'EVENT_FULL',
  'a full event without a waitlist is still full');
select pg_temp.as_('host');
select pg_temp.check(public.api_event_update(pg_temp.ev('auto'), jsonb_build_object('auto_accept', false,
    'expected_version', (select version from events where id = pg_temp.ev('auto'))))->'data'->>'auto_accept' = 'false',
  'the host can switch to approving requests');

-- A host who doesn't play (ticket 22) ------------------------------------------------------------
select pg_temp.as_('host');
select pg_temp.publish('organiser', '{"capacity": 2, "auto_accept": true, "host_plays": false, "payment_mode": "free", "price_minor": 0}');
select pg_temp.check((public.api_event_detail(pg_temp.ev('organiser'))->'data'->>'participant_count')::int = 0
    and (public.api_event_detail(pg_temp.ev('organiser'))->'data'->>'spots_left')::int = 2,
  'a host who does not play takes no place');
select pg_temp.as_('ann');  select public.api_event_request(pg_temp.ev('organiser'), null);
select pg_temp.as_('dan');
select pg_temp.check(pg_temp.st(public.api_event_request(pg_temp.ev('organiser'), null)) = 'accepted',
  'so every place goes to players');
select pg_temp.as_('host');
select pg_temp.check(public.api_event_update(pg_temp.ev('organiser'), jsonb_build_object('host_plays', true,
    'expected_version', (select version from events where id = pg_temp.ev('organiser'))))->'error'->'field_errors'->>'host_plays' = 'full',
  'the host can join in only while a place is free');
select pg_temp.check(public.api_event_detail(pg_temp.ev('organiser'))->'data'->'roster' @> '[{"role": "host"}]',
  'the host stays in the roster (chat, management)');

-- Start time --------------------------------------------------------------------------------------
reset role;
update events set start_at = now() - interval '5 minutes', end_at = now() + interval '1 hour' where id = pg_temp.ev('paid');
select pg_temp.as_('cat');
select pg_temp.check(public.api_event_detail(pg_temp.ev('paid'))->'data'->'viewer'->>'membership_status' = 'expired'
    and public.api_event_detail(pg_temp.ev('paid'))->'data'->'viewer'->>'action' = 'started',
  'open requests count as expired from the start');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('paid'), null)) = 'EVENT_STARTED',
  'no requests after the start');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.err(public.api_event_decision(pg_temp.ev('paid'), pg_temp.u('ann'), 'accept', null)) = 'EVENT_STARTED',
  'no admissions after the start');
select pg_temp.check(jsonb_array_length(public.api_event_requests(pg_temp.ev('paid'))->'data'->'requests') = 0,
  'the request list empties at the start');
reset role;
select pg_temp.check(public.expire_started_requests() >= 2, 'the worker expires requests of started events');
select pg_temp.check((select status from event_memberships where event_id = pg_temp.ev('paid') and user_id = pg_temp.u('cat')) = 'expired'
    and pg_temp.notes('cat', 'request_expired') = 1, 'the worker expires open requests and tells each person');
select pg_temp.check(public.expire_started_requests() = 0, 'expiring again does nothing');
select pg_temp.check(pg_temp.notes('cat', 'request_expired') = 1, 'and notifies nobody twice');
select pg_temp.check(not has_function_privilege('authenticated', 'public.expire_started_requests()', 'EXECUTE'),
  'members cannot run expiry');

rollback;
