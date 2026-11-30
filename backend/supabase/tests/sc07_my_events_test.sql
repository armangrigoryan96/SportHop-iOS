-- SC-07 database tests: My events tabs and paging, attendance, the "play again?" answer,
-- duplicating an event and persisting completion. Plain SQL: run with scripts/test-db.sh.
-- Everything is rolled back.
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
grant select on events, event_memberships, event_private, payment_records, audit_logs to anon, authenticated;
alter table events disable row level security;
alter table event_memberships disable row level security;
alter table event_private disable row level security;
alter table payment_records disable row level security;
alter table audit_logs disable row level security;

create function pg_temp.u(name text) returns uuid language sql as $$ select id from t where t.name = $1 $$;
create function pg_temp.ev(name text) returns uuid language sql as $$ select id from e where e.name = $1 $$;
create function pg_temp.as_(name text) returns void language sql as $$ select pg_temp.act_as(pg_temp.u(name)) $$;
create function pg_temp.err(answer jsonb) returns text language sql as $$ select answer->'error'->>'code' $$;
create function pg_temp.at(hours numeric) returns text language sql as $$
  select to_char((now() + hours * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;
create function pg_temp.publish(name text, hours numeric, extra jsonb default '{}') returns uuid language plpgsql as $$
declare id uuid;
begin
  id := (public.api_event_create(jsonb_build_object(
    'title', 'Football ' || name, 'description', 'Friendly five-a-side, all levels welcome.',
    'sport_id', 'football', 'city_id', 'tbilisi', 'auto_accept', false,  -- the host approves (ticket 21)
    'venue', jsonb_build_object('name', 'Vake Park pitch', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', pg_temp.at(hours), 'end_at', pg_temp.at(hours + 2), 'capacity', 6,
    'event_languages', jsonb_build_array('en'), 'payment_mode', 'free', 'price_minor', 0) || extra,
    gen_random_uuid())->'data'->>'id')::uuid;
  perform public.api_event_publish(id, null);
  insert into e values (name, id);
  return id;
end $$;
create function pg_temp.request(who text, ev text) returns jsonb language sql as $$
  select pg_temp.as_(who); select public.api_event_request(pg_temp.ev(ev), null)
$$;
create function pg_temp.accept(who text, ev text) returns jsonb language sql as $$
  select pg_temp.as_('host'); select public.api_event_decision(pg_temp.ev(ev), pg_temp.u(who), 'accept', null)
$$;
-- Names of the caller's cards in one section, in order, with membership status (or phase for drafts).
create function pg_temp.tab(section text) returns text language sql as $$
  select coalesce(string_agg(coalesce(e.name, c->>'title') || ':' || coalesce(c->>'membership_status', c->>'phase'), ',' order by n), '')
  from jsonb_array_elements(public.api_me_events(section, null)->'data') with ordinality a(c, n)
  left join e on e.id = (c->>'id')::uuid
$$;
create function pg_temp.card(section text, ev text) returns jsonb language sql as $$
  select c from jsonb_array_elements(public.api_me_events(section, null)->'data') c where c->>'id' = pg_temp.ev(ev)::text
$$;
-- Moves an event in time (both ends, so its length stays valid).
create function pg_temp.shift(ev text, start_hours numeric) returns void language sql as $$
  update events set start_at = now() + start_hours * interval '1 hour', end_at = now() + (start_hours + 2) * interval '1 hour'
  where id = pg_temp.ev(ev)
$$;
grant execute on all functions in schema pg_temp to anon, authenticated;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc07.test' from unnest(array['host', 'ann', 'bob', 'cat', 'pager']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc07.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id;
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t;
insert into profile_photos (owner_id, storage_key, slot, review_status) select id, name || '/1', 1, 'approved' from t;

\o /dev/null
select pg_temp.as_('host');
select pg_temp.publish('soon', 48);
select pg_temp.publish('later', 72);
select pg_temp.publish('old', 24, '{"payment_mode": "pay_organizer", "price_minor": 1500, "booking_status": "host_reserved",
  "payment_instructions": "Send 15 GEL", "external_group_url": "https://t.me/+AbCdEf123"}');
select pg_temp.publish('gone', 30);
insert into e values ('draft', (public.api_event_create('{"title": "Draft game"}', gen_random_uuid())->'data'->>'id')::uuid);

select pg_temp.request('ann', 'soon');  select pg_temp.accept('ann', 'soon');
select pg_temp.request('ann', 'later');
select pg_temp.request('ann', 'old');   select pg_temp.accept('ann', 'old');
select pg_temp.request('ann', 'gone');  select pg_temp.accept('ann', 'gone');
select pg_temp.request('bob', 'soon');
select pg_temp.as_('host'); select public.api_event_decision(pg_temp.ev('soon'), pg_temp.u('bob'), 'decline', null);
select pg_temp.request('bob', 'old');   select pg_temp.accept('bob', 'old');
select pg_temp.request('cat', 'later');
select pg_temp.as_('cat'); select public.api_event_leave(pg_temp.ev('later'));
select pg_temp.request('cat', 'old');
select pg_temp.as_('host'); select public.api_event_cancel(pg_temp.ev('gone'), 'Pitch closed');
reset role;
select pg_temp.shift('old', -3);   -- ended an hour ago; cat's request there is now expired
\o

-- Tabs --------------------------------------------------------------------------------------------
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.tab('upcoming') = 'soon:accepted,later:pending',
  'Upcoming: accepted and pending future events, soonest first');
select pg_temp.check(pg_temp.tab('past') = 'gone:accepted,old:accepted',
  'Past: the cancelled and the ended event, latest first');
select pg_temp.check(pg_temp.tab('hosting') = '', 'a participant hosts nothing');
select pg_temp.check(pg_temp.card('past', 'gone')->>'phase' = 'cancelled' and pg_temp.card('past', 'old')->>'phase' = 'ended',
  'past cards say why they are history');
select pg_temp.check(pg_temp.card('upcoming', 'soon') ?& array['start_at', 'timezone', 'city_id', 'sport_id', 'venue_name', 'price_minor', 'currency']
    and pg_temp.card('upcoming', 'soon')->>'role' = 'participant' and pg_temp.card('upcoming', 'soon')->>'request_count' is null,
  'cards carry date, city, sport, venue and cost, and no host counts');
select pg_temp.as_('bob');
select pg_temp.check(pg_temp.tab('past') = 'soon:declined,old:accepted' and pg_temp.tab('upcoming') = '',
  'a declined request is history even before the event');
select pg_temp.as_('cat');
select pg_temp.check(pg_temp.tab('past') = 'later:left,old:expired' and pg_temp.tab('upcoming') = '',
  'a withdrawn future event and an expired request show in Past with their status');
select pg_temp.check(pg_temp.card('past', 'later')->>'phase' = 'upcoming', 'the withdrawn event is still upcoming itself');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.tab('hosting') = 'draft:draft,soon:accepted,later:accepted',
  'Hosting: drafts first, then own upcoming events');
select pg_temp.check(pg_temp.tab('upcoming') = '', 'own events are not repeated in Upcoming');
select pg_temp.check(pg_temp.tab('past') = 'gone:accepted,old:accepted' and pg_temp.tab('hosted_past') = 'gone:accepted,old:accepted',
  'hosted history holds the cancelled and the ended event');
select pg_temp.check((pg_temp.card('hosting', 'later')->>'request_count')::int = 1
    and pg_temp.card('hosting', 'later')->>'role' = 'host'
    and (pg_temp.card('past', 'old')->>'attendance_open')::boolean
    and not (pg_temp.card('past', 'gone')->>'attendance_open')::boolean,
  'host cards carry the request count and whether attendance can be marked');
select pg_temp.check(pg_temp.err(public.api_me_events('joined', null)) = 'VALIDATION'
    and pg_temp.err(public.api_me_events('past', 'not a cursor')) = 'VALIDATION',
  'unknown sections and broken cursors are rejected');
select pg_temp.act_as(null);
select pg_temp.check(not has_function_privilege('anon', 'public.api_me_events(text, text)', 'EXECUTE'), 'guests have no My events');

-- In progress: accepted places stay upcoming until the end, requests expire at the start.
reset role;
select pg_temp.shift('later', -1);
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.tab('upcoming') = 'soon:accepted' and pg_temp.tab('past') = 'gone:accepted,later:expired,old:accepted',
  'a pending request moves to Past as expired at the start time');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.card('hosting', 'later')->>'phase' = 'in_progress', 'a running event stays in Hosting');
reset role;
select pg_temp.shift('later', 72);

-- Paging ------------------------------------------------------------------------------------------
reset role;
insert into events (host_id, title, description, sport_id, city_id, venue_name, venue_address, location, start_at, end_at,
  timezone, capacity, event_languages, currency, status, published_at)
select pg_temp.u('host'), 'Paged game ' || n, 'Friendly five-a-side, all levels welcome.', 'football', 'tbilisi',
  'Vake Park pitch', 'Chavchavadze Ave', extensions.st_setsrid(extensions.st_makepoint(44.75, 41.71), 4326)::extensions.geography,
  now() + n * interval '1 day', now() + n * interval '1 day' + interval '2 hours', 'Asia/Tbilisi', 6, '{en}', 'GEL', 'published', now()
from generate_series(1, 25) n;
insert into event_memberships (event_id, user_id, status)
select id, pg_temp.u('pager'), 'accepted' from events where title like 'Paged game %';
select pg_temp.as_('pager');
select pg_temp.check(jsonb_array_length(public.api_me_events('upcoming', null)->'data') = 20
    and public.api_me_events('upcoming', null)->>'next_cursor' is not null,
  'Upcoming comes 20 at a time with a cursor');
select pg_temp.check((
    select jsonb_array_length(p2->'data') = 5 and p2->>'next_cursor' is null
      and (p2->'data'->0->>'start_at')::timestamptz > (p1->'data'->19->>'start_at')::timestamptz
    from (select public.api_me_events('upcoming', null) p1) a,
      lateral (select public.api_me_events('upcoming', a.p1->>'next_cursor') p2) b),
  'the next page continues where the first ended');

-- Attendance --------------------------------------------------------------------------------------
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(public.api_event_attendance(pg_temp.ev('old'), pg_temp.u('bob'), 'no_show')) = 'NOT_FOUND',
  'only the host marks attendance');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.err(public.api_event_attendance(pg_temp.ev('soon'), pg_temp.u('ann'), 'attended')) = 'EVENT_NOT_ENDED',
  'not before the end');
select pg_temp.check(pg_temp.err(public.api_event_attendance(pg_temp.ev('gone'), pg_temp.u('ann'), 'attended')) = 'EVENT_CANCELLED',
  'not for a cancelled event');
select pg_temp.check(pg_temp.err(public.api_event_attendance(pg_temp.ev('old'), pg_temp.u('cat'), 'attended')) = 'NOT_FOUND',
  'only accepted members can be marked');
select pg_temp.check(pg_temp.err(public.api_event_attendance(pg_temp.ev('old'), pg_temp.u('bob'), 'late')) = 'VALIDATION',
  'attended, no_show or unknown only');
select pg_temp.check((select attendance = 'unknown' from event_memberships where event_id = pg_temp.ev('old') and user_id = pg_temp.u('ann')),
  'attendance starts unknown, not inferred from acceptance');
create temp table pay_before as select status, updated_at from payment_records where event_id = pg_temp.ev('old') and participant_id = pg_temp.u('bob');
select pg_temp.check(public.api_event_attendance(pg_temp.ev('old'), pg_temp.u('bob'), 'no_show')->'data'->>'attendance' = 'no_show',
  'the host marks a no-show');
select public.api_event_attendance(pg_temp.ev('old'), pg_temp.u('bob'), 'no_show');
select public.api_event_attendance(pg_temp.ev('old'), pg_temp.u('ann'), 'attended');
select pg_temp.check((select count(*) from audit_logs where action = 'attendance.no_show'
      and target_id in (select id from event_memberships where event_id = pg_temp.ev('old'))) = 1
    and (select count(*) from audit_logs where action = 'attendance.attended'
      and target_id in (select id from event_memberships where event_id = pg_temp.ev('old'))) = 1,
  'each change is audited once');
select pg_temp.check((select r.status = b.status and r.updated_at = b.updated_at
    from payment_records r, pay_before b where r.event_id = pg_temp.ev('old') and r.participant_id = pg_temp.u('bob')),
  'a no-show does not touch the payment record');
select pg_temp.check((select string_agg(r->>'attendance', ',' order by r->>'display_name')
    from jsonb_array_elements(public.api_event_detail(pg_temp.ev('old'))->'data'->'roster') r where r->>'role' = 'participant')
    = 'attended,no_show',
  'the host sees attendance in the roster');
select pg_temp.as_('ann');
select pg_temp.check(not exists (select 1 from jsonb_array_elements(public.api_event_detail(pg_temp.ev('old'))->'data'->'roster') r
    where r ? 'attendance'),
  'other members never see attendance');
select pg_temp.as_('bob');
select pg_temp.check(public.api_event_detail(pg_temp.ev('old'))->'data'->'viewer'->>'attendance' = 'no_show'
    and pg_temp.card('past', 'old')->>'attendance' = 'no_show',
  'the subject sees their own mark');
select pg_temp.check(not exists (select 1 from jsonb_each(public.api_profile(pg_temp.u('bob'))->'data') kv
    where kv.key ilike '%attend%' or kv.key ilike '%reliab%' or kv.key ilike '%show%'),
  'profiles have no attendance or reliability score');

-- Feedback ----------------------------------------------------------------------------------------
select pg_temp.check(not has_table_privilege('authenticated', 'public.event_feedback', 'SELECT'),
  'members cannot read feedback');
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.card('past', 'old')->>'feedback' = 'open'
    and public.api_event_detail(pg_temp.ev('old'))->'data'->'viewer'->>'feedback' = 'open',
  'accepted members are asked after the end');
select pg_temp.check(pg_temp.err(public.api_event_feedback(pg_temp.ev('old'), 'maybe')) = 'VALIDATION', 'yes, no or skip only');
select pg_temp.check(public.api_event_feedback(pg_temp.ev('old'), 'yes')->'data'->>'answer' = 'yes', 'ann answers yes');
select pg_temp.check(public.api_event_feedback(pg_temp.ev('old'), 'no')->'data'->>'answer' = 'yes'
    and pg_temp.card('past', 'old')->>'feedback' = 'answered',
  'the first answer stands');
select pg_temp.check(pg_temp.err(public.api_event_feedback(pg_temp.ev('soon'), 'yes')) = 'FEEDBACK_CLOSED', 'not before the end');
select pg_temp.check(pg_temp.err(public.api_event_feedback(pg_temp.ev('gone'), 'yes')) = 'FEEDBACK_CLOSED'
    and pg_temp.card('past', 'gone')->>'feedback' is null,
  'not for a cancelled event');
select pg_temp.as_('cat');
select pg_temp.check(pg_temp.err(public.api_event_feedback(pg_temp.ev('old'), 'yes')) = 'NOT_FOUND', 'not from expired requests');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.err(public.api_event_feedback(pg_temp.ev('old'), 'yes')) = 'NOT_FOUND'
    and pg_temp.card('past', 'old')->>'feedback' is null,
  'the host is not asked');
reset role;
select pg_temp.check((select count(*) from event_feedback where event_id in (select id from e)) = 1, 'one answer stored');

-- Duplicate ---------------------------------------------------------------------------------------
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(public.api_event_duplicate(pg_temp.ev('old'), gen_random_uuid())) = 'NOT_FOUND',
  'only the host duplicates');
select pg_temp.as_('host');
create temp table dup (key uuid, answer jsonb);
grant select, insert on dup to authenticated;
insert into dup select k, public.api_event_duplicate(pg_temp.ev('old'), k) from (select gen_random_uuid() k) x;
select pg_temp.check((select answer->'data'->>'status' = 'draft' and answer->'data'->>'start_at' is null
    and answer->'data'->>'end_at' is null and answer->'data'->>'booking_status' = 'not_yet_reserved'
    and answer->'data'->>'payment_instructions' = '' and answer->'data'->>'external_group_url' is null
    and answer->'data'->>'title' = 'Football old' and answer->'data'->>'price_minor' = '1500'
    and answer->'data'->'venue'->>'name' = 'Vake Park pitch' and (answer->'data'->>'participant_count')::int = 0
    from dup),
  'the copy keeps public fields and venue, clears times, booking, instructions and group link');
select pg_temp.check((select (select count(*) from event_memberships where event_id = (answer->'data'->>'id')::uuid) = 0
    and (select count(*) from payment_records where event_id = (answer->'data'->>'id')::uuid) = 0
    from dup),
  'no members or payment records on the copy');
select pg_temp.check((select public.api_event_duplicate(pg_temp.ev('old'), key)->'data'->>'id' = answer->'data'->>'id' from dup),
  'a retry returns the same draft');
select pg_temp.check((select public.api_event_duplicate(pg_temp.ev('soon'), gen_random_uuid())->'data'->>'booking_status') = 'not_needed',
  'not_needed stays not_needed');
select pg_temp.check(pg_temp.tab('hosting') like '%Football old:draft%' and pg_temp.tab('hosting') like '%Football soon:draft%',
  'copies appear as drafts in Hosting');

-- Completion and the attendance window ------------------------------------------------------------
select pg_temp.check(not has_function_privilege('authenticated', 'public.complete_ended_events()', 'EXECUTE'),
  'members cannot run the completion job');
reset role;
select pg_temp.check(public.complete_ended_events() >= 1, 'the job reports completed events');
select pg_temp.check((select status from events where id = pg_temp.ev('old')) = 'completed'
    and (select status from events where id = pg_temp.ev('soon')) = 'published',
  'the job completes ended events only');
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.tab('past') like '%old:accepted%' and pg_temp.card('past', 'old')->>'phase' = 'ended',
  'completed events stay in Past');
select pg_temp.as_('host');
select pg_temp.check(public.api_event_attendance(pg_temp.ev('old'), pg_temp.u('bob'), 'attended')->'data'->>'attendance' = 'attended',
  'the host can correct a mark within the window');
reset role;
update events set start_at = now() - interval '8 days 2 hours', end_at = now() - interval '8 days' where id = pg_temp.ev('old');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.err(public.api_event_attendance(pg_temp.ev('old'), pg_temp.u('bob'), 'no_show')) = 'ATTENDANCE_CLOSED'
    and not (pg_temp.card('past', 'old')->>'attendance_open')::boolean,
  'marking closes seven days after the end');

rollback;
