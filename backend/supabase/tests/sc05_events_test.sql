-- SC-05 database tests: drafts, validation, publication, locked edits, cancellation, deletion
-- and the venue list. Plain SQL (no pgTAP): run with scripts/test-db.sh. Everything is rolled back.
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
-- Lets the checks below look at the tables while acting as a member. Rolled back with the rest;
-- the commands are security definer, so this does not change what they can do.
grant select on events, event_memberships, chat_reads, notifications, outbox, venues, payment_records
  to anon, authenticated;
alter table events disable row level security;
alter table event_memberships disable row level security;
alter table chat_reads disable row level security;
alter table notifications disable row level security;
alter table outbox disable row level security;
alter table venues disable row level security;
alter table payment_records disable row level security;

-- ISO time `hours` from now, as the app sends it.
create function pg_temp.at(hours numeric) returns text language sql as $$
  select to_char((now() + hours * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;
-- A complete, valid event in Tbilisi, with `extra` merged over it.
create function pg_temp.valid(extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object(
    'title', 'Sunday football', 'description', 'Friendly five-a-side, all levels welcome.',
    'sport_id', 'football', 'city_id', 'tbilisi',
    'venue', jsonb_build_object('name', 'Vake Park pitch', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', pg_temp.at(48), 'end_at', pg_temp.at(50), 'capacity', 10,
    'event_languages', jsonb_build_array('en', 'ru'), 'payment_mode', 'pay_at_venue', 'price_minor', 1500,
    'payment_instructions', 'Cash to Host', 'external_group_url', 'https://t.me/+AbCdEf123') || extra
$$;
create function pg_temp.err(answer jsonb) returns text language sql as $$
  select answer->'error'->>'code'
$$;
create function pg_temp.field(answer jsonb, name text) returns text language sql as $$
  select answer->'error'->'field_errors'->>name
$$;
create function pg_temp.create(p jsonb) returns jsonb language sql as $$
  select public.api_event_create(p, gen_random_uuid())
$$;
create function pg_temp.id(event_name text) returns uuid language sql as $$
  select id from e where name = event_name
$$;
create function pg_temp.version(event_name text) returns integer language sql as $$
  select (public.api_event_edit(pg_temp.id(event_name))->'data'->>'version')::integer
$$;
create function pg_temp.patch(event_name text, p jsonb) returns jsonb language sql as $$
  select public.api_event_update(pg_temp.id(event_name), p || jsonb_build_object('expected_version', pg_temp.version(event_name)))
$$;
grant execute on all functions in schema pg_temp to anon, authenticated;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc05.test' from unnest(array[
  'host', 'other', 'unready', 'guest1', 'guest2', 'guest3', 'busy']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc05.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id;
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t;
insert into profile_photos (owner_id, storage_key, slot, review_status)
select id, name || '/1', 1, 'approved' from t where name <> 'unready';
insert into venues (city_id, name, address, location, source) values
  ('tbilisi', 'Dinamo Arena courts', 'Tsereteli Ave 2', extensions.st_setsrid(extensions.st_makepoint(44.79, 41.73), 4326), 'admin'),
  ('yerevan', 'Republican Stadium', 'Tsitsernakaberd Hwy', extensions.st_setsrid(extensions.st_makepoint(44.50, 40.18), 4326), 'admin');
insert into t select 'yerevan_venue', id from venues where name = 'Republican Stadium';

-- Who may create ----------------------------------------------------------------------------------
select pg_temp.act_as(null);
select pg_temp.check(not has_function_privilege('anon', 'public.api_event_create(jsonb, uuid)', 'EXECUTE'),
  'guests cannot call event commands');
select pg_temp.act_as((select id from t where name = 'unready'));
select pg_temp.check(pg_temp.err(pg_temp.create(pg_temp.valid())) = 'PROFILE_INCOMPLETE',
  'a host needs a ready profile');

select pg_temp.act_as((select id from t where name = 'host'));
select pg_temp.check(pg_temp.err(public.api_event_create(pg_temp.valid(), null)) = 'VALIDATION',
  'create needs an idempotency key');

-- Field validation --------------------------------------------------------------------------------
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"title": "Hi"}')), 'title') = 'length', 'title 5-80');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"description": "too short"}')), 'description') = 'length',
  'description 20-2000');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"surprise": 1}')), 'surprise') = 'unknown_field',
  'unknown fields are rejected');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid(jsonb_build_object('start_at', pg_temp.at(-1)))), 'start_at') = 'in_past',
  'start must be in the future by the server clock');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid(jsonb_build_object(
    'start_at', pg_temp.at(24 * 91), 'end_at', pg_temp.at(24 * 91 + 1)))), 'start_at') = 'too_far',
  'start within 90 days');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid(jsonb_build_object('end_at', pg_temp.at(48.1)))), 'end_at') = 'too_short',
  'at least 15 minutes');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid(jsonb_build_object('end_at', pg_temp.at(61)))), 'end_at') = 'too_long',
  'at most 12 hours');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid(jsonb_build_object('end_at', pg_temp.at(47)))), 'end_at') = 'before_start',
  'end after start');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"start_at": "2027-01-01T10:00:00"}')), 'start_at') = 'invalid',
  'times need an explicit offset');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"capacity": 1}')), 'capacity') = 'range'
    and pg_temp.field(pg_temp.create(pg_temp.valid('{"capacity": 51}')), 'capacity') = 'range'
    and pg_temp.field(pg_temp.create(pg_temp.valid('{"capacity": 5.5}')), 'capacity') = 'range',
  'capacity 2-50, whole number');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"currency": "USD"}')), 'currency') = 'not_city_currency',
  'currency must be the city currency');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"price_minor": 12.5}')), 'price_minor') = 'invalid'
    and pg_temp.field(pg_temp.create(pg_temp.valid('{"price_minor": -5}')), 'price_minor') = 'invalid',
  'price is a non-negative integer in minor units');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"event_languages": ["en","ru","ka","hy","de","fr"]}')), 'event_languages') = 'too_many',
  'at most 5 languages');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"venue": {"name": "Far", "address": "Batumi", "lat": 41.64, "lng": 41.63}}')), 'venue') = 'outside_city',
  'pin must be in the event city');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid(jsonb_build_object('venue', jsonb_build_object(
    'id', (select id from t where name = 'yerevan_venue'))))), 'venue') = 'outside_city',
  'listed venue must be in the event city');
select pg_temp.check(pg_temp.field(pg_temp.create(pg_temp.valid('{"venue": {"lat": 41.7, "lng": 44.8}}')), 'venue') = 'name',
  'a pin needs a name');

-- External group links: exact hostnames only.
create temp table links (url text, ok boolean);
grant select on links to authenticated;
insert into links values
  ('https://t.me/+AbCdEf123', true), ('https://t.me/joinchat/AbC_d-e', true),
  ('https://chat.whatsapp.com/AbCdEf123', true),
  ('http://t.me/+AbC', false), ('https://t.me.evil.com/+AbC', false), ('https://evil.t.me/+AbC', false),
  ('https://user:pass@t.me/+AbC', false), ('https://t.me@evil.com/x', false), ('https://t.me:8443/+AbC', false),
  ('https://t.me/+AbC?x=1', false), ('https://xt.me/+AbC', false), ('https://whatsapp.com/AbC', false),
  ('https://chat.whatsapp.com.evil.io/AbC', false), ('https://example.com', false), ('javascript:alert(1)', false);
select pg_temp.check(bool_and((pg_temp.create(pg_temp.valid(jsonb_build_object('external_group_url', url))) ? 'data') = ok),
  'only https t.me and chat.whatsapp.com invite links are accepted') from links;

-- Drafts ------------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.create('{"title": "Half-done idea"}') ? 'data', 'a draft may be incomplete');
select pg_temp.check((pg_temp.create(pg_temp.valid('{"payment_mode": "free", "price_minor": 900}'))->'data'->>'price_minor')::int = 0,
  'free forces the amount to 0');
select pg_temp.check((select (r->'data'->>'currency') = 'GEL' and (r->'data'->>'timezone') = 'Asia/Tbilisi'
    from pg_temp.create(pg_temp.valid()) r),
  'currency and timezone come from the city');

insert into e select 'main', (public.api_event_create(pg_temp.valid(), '00000000-0000-0000-0000-00000000aaaa')->'data'->>'id')::uuid;
select pg_temp.check((public.api_event_create(pg_temp.valid('{"title": "Changed title"}'), '00000000-0000-0000-0000-00000000aaaa')->'data'->>'id')::uuid = pg_temp.id('main'),
  'retrying create with the same key returns the same draft');
select pg_temp.check((select count(*) from events where create_key = '00000000-0000-0000-0000-00000000aaaa') = 1,
  'retry created nothing new');
select pg_temp.check(public.api_event_edit(pg_temp.id('main'))->'data'->>'external_group_url' = 'https://t.me/+AbCdEf123',
  'host sees private fields in the editor');

select pg_temp.act_as(null);
select pg_temp.check(public.api_event_detail(pg_temp.id('main'))->'error'->>'status' = '404', 'guests cannot open a draft');
select pg_temp.check(not exists (select 1 from jsonb_array_elements(public.api_events_search('{"city": "tbilisi"}')->'data') i
  where (i->>'id')::uuid = pg_temp.id('main')), 'drafts are not in discovery');
select pg_temp.act_as((select id from t where name = 'other'));
select pg_temp.check(public.api_event_detail(pg_temp.id('main'))->'error'->>'status' = '404', 'other members cannot open a draft');
select pg_temp.check(pg_temp.err(public.api_event_edit(pg_temp.id('main'))) = 'NOT_FOUND', 'other members cannot open the editor');
select pg_temp.check(pg_temp.err(public.api_event_update(pg_temp.id('main'), '{"expected_version": 1, "title": "Hijacked event"}')) = 'NOT_FOUND',
  'other members cannot edit');
select pg_temp.check(pg_temp.err(public.api_event_publish(pg_temp.id('main'), null)) = 'NOT_FOUND', 'other members cannot publish');

-- Editing a draft ---------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'host'));
select pg_temp.check(pg_temp.err(public.api_event_update(pg_temp.id('main'), '{"title": "No version given"}')) = 'VALIDATION',
  'edit needs expected_version');
select pg_temp.check((pg_temp.patch('main', '{"title": "Sunday football v2"}')->'data'->>'version')::int = 2, 'edit bumps the version');
select pg_temp.check(pg_temp.err(public.api_event_update(pg_temp.id('main'), '{"expected_version": 1, "title": "Stale edit"}')) = 'VERSION_CONFLICT'
    and pg_temp.field(public.api_event_update(pg_temp.id('main'), '{"expected_version": 1, "title": "Stale edit"}'), 'current_version') = '2',
  'stale edits get 409 with the current version');
select pg_temp.check((pg_temp.patch('main', '{"title": "Sunday football v2"}')->'data'->>'version')::int = 2,
  'a no-op edit keeps the version');
select pg_temp.check(pg_temp.field(pg_temp.patch('main', '{"external_group_url": "https://t.me.evil.com/x"}'), 'external_group_url') = 'not_allowed',
  'edits check links too');

-- Publishing --------------------------------------------------------------------------------------
insert into e select 'incomplete', (pg_temp.create('{"title": "Half-done idea"}')->'data'->>'id')::uuid;
select pg_temp.check(pg_temp.field(public.api_event_publish(pg_temp.id('incomplete'), null), 'venue') = 'required',
  'publish needs every required field');
select pg_temp.check(pg_temp.err(public.api_event_publish(pg_temp.id('main'), 1)) = 'VERSION_CONFLICT',
  'publishing a version the host did not preview is refused');
select pg_temp.check(public.api_event_publish(pg_temp.id('main'), 2)->'data'->>'status' = 'published', 'publish');
select pg_temp.check(public.api_event_publish(pg_temp.id('main'), 2)->'data'->>'status' = 'published', 'publish retry answers the same');
select pg_temp.check((select count(*) from event_memberships where event_id = pg_temp.id('main') and role = 'host' and status = 'accepted') = 1
    and (select count(*) from event_memberships where event_id = pg_temp.id('main')) = 1,
  'exactly one host membership');
select pg_temp.check((select count(*) from chat_reads where event_id = pg_temp.id('main')) = 1, 'exactly one event chat for the host');
select pg_temp.check((select venue_id is not null from events where id = pg_temp.id('main'))
    and (select source = 'manual' from venues v join events ev on ev.venue_id = v.id where ev.id = pg_temp.id('main')),
  'the placed pin became the host''s venue');

select pg_temp.act_as(null);
select pg_temp.check(public.api_event_detail(pg_temp.id('main'))->'data'->>'status' = 'published'
    and public.api_event_detail(pg_temp.id('main'))::text !~ 't\.me|Cash to Host',
  'published event is public, without private fields');

-- Venues ------------------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'host'));
select pg_temp.check((select string_agg(v->>'name', ',' order by n) from jsonb_array_elements(public.api_venues('tbilisi', null)->'data') with ordinality a(v, n))
  = 'Dinamo Arena courts,Vake Park pitch', 'host sees curated venues first, then own pins');
select pg_temp.check(jsonb_array_length(public.api_venues('tbilisi', 'dinamo')->'data') = 1
    and jsonb_array_length(public.api_venues('tbilisi', '%')->'data') = 0, 'venue search, wildcards are literal');
select pg_temp.act_as((select id from t where name = 'other'));
select pg_temp.check(jsonb_array_length(public.api_venues('tbilisi', null)->'data') = 1, 'other members do not see someone''s pins');

-- Locked commitments ------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'host'));
select pg_temp.check(pg_temp.patch('main', jsonb_build_object('start_at', pg_temp.at(49), 'end_at', pg_temp.at(51))) ? 'data',
  'before anyone joins, the host can move the time');
reset role;
insert into event_memberships (event_id, user_id, status) values
  (pg_temp.id('main'), (select id from t where name = 'guest1'), 'accepted'),
  (pg_temp.id('main'), (select id from t where name = 'guest2'), 'pending'),
  (pg_temp.id('main'), (select id from t where name = 'guest3'), 'waitlisted');
insert into payment_records (event_id, participant_id, status)
values (pg_temp.id('main'), (select id from t where name = 'guest1'), 'participant_reported');
select pg_temp.act_as((select id from t where name = 'host'));
select pg_temp.check(public.api_event_edit(pg_temp.id('main'))->'data'->>'locked' = 'true', 'editor says the event is locked');
select pg_temp.check(pg_temp.err(pg_temp.patch('main', jsonb_build_object('start_at', pg_temp.at(72), 'end_at', pg_temp.at(74)))) = 'EVENT_LOCKED'
    and pg_temp.err(pg_temp.patch('main', '{"price_minor": 500}')) = 'EVENT_LOCKED'
    and pg_temp.err(pg_temp.patch('main', '{"payment_mode": "free"}')) = 'EVENT_LOCKED'
    and pg_temp.err(pg_temp.patch('main', '{"sport_id": "tennis"}')) = 'EVENT_LOCKED'
    and pg_temp.err(pg_temp.patch('main', '{"venue": {"name": "Other pitch", "address": "Somewhere", "lat": 41.72, "lng": 44.78}}')) = 'EVENT_LOCKED',
  'after someone is accepted, sport, venue, times and price are locked');
select pg_temp.check(pg_temp.field(pg_temp.patch('main', '{"capacity": 5}'), 'capacity') = 'locked', 'capacity cannot shrink once locked');
select pg_temp.check((pg_temp.patch('main', '{"capacity": 12, "title": "Sunday football (fixed)", "description": "Friendly five-a-side, bring water and shin pads.", "booking_status": "host_reserved", "equipment_notes": "Shin pads"}')->'data'->>'capacity')::int = 12,
  'title, description, equipment, booking and more places are still allowed');
select pg_temp.check((select count(*) from notifications where event_id = pg_temp.id('main') and type = 'event_updated') = 3
    and (select count(*) from outbox where kind = 'push' and payload->>'event_id' = pg_temp.id('main')::text) = 3,
  'accepted, pending and waitlisted members each get one update notice (host none)');

insert into e select 'small', (pg_temp.create(pg_temp.valid('{"capacity": 3}'))->'data'->>'id')::uuid;
select pg_temp.check(public.api_event_publish(pg_temp.id('small'), null) ? 'data', 'publish second event');
reset role;
insert into event_memberships (event_id, user_id, status) values
  (pg_temp.id('small'), (select id from t where name = 'guest1'), 'accepted'),
  (pg_temp.id('small'), (select id from t where name = 'guest2'), 'accepted');
select pg_temp.act_as((select id from t where name = 'host'));
select pg_temp.check(pg_temp.field(pg_temp.patch('small', '{"capacity": 2}'), 'capacity') = 'below_accepted',
  'capacity never below the accepted count');

-- Cancellation ------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.field(public.api_event_cancel(pg_temp.id('main'), '  '), 'reason') = 'length', 'cancel needs a reason');
select pg_temp.check(public.api_event_cancel(pg_temp.id('main'), 'Pitch flooded')->'data'->>'status' = 'cancelled', 'cancel');
select pg_temp.check(public.api_event_cancel(pg_temp.id('main'), 'Pitch flooded again')->'data'->>'cancel_reason' = 'Pitch flooded',
  'cancel retry changes nothing');
select pg_temp.check((select count(*) from notifications where event_id = pg_temp.id('main') and type = 'event_cancelled') = 3
    and (select count(*) from outbox where dedupe_key like 'event_cancelled:' || pg_temp.id('main') || ':%') = 3,
  'exactly one cancellation notice per member, host excluded');
select pg_temp.check((select string_agg(status::text, ',' order by status::text) from event_memberships
    where event_id = pg_temp.id('main') and role = 'participant') = 'accepted,expired,expired',
  'open requests expire, accepted members keep their archive');
select pg_temp.check((select status = 'participant_reported' from payment_records where event_id = pg_temp.id('main')),
  'payment records are kept as they were');
select pg_temp.check(pg_temp.err(pg_temp.patch('main', '{"title": "Back from the dead"}')) = 'EVENT_CANCELLED', 'no edits after cancel');
select pg_temp.check(pg_temp.err(public.api_event_delete(pg_temp.id('main'))) = 'EVENT_NOT_DRAFT', 'published events are not deleted');
select pg_temp.act_as(null);
select pg_temp.check(public.api_event_detail(pg_temp.id('main'))->'data'->'viewer'->>'action' = 'cancelled'
    and public.api_event_detail(pg_temp.id('main'))->'data'->>'cancel_reason' = 'Pitch flooded',
  'details show cancelled with the reason');
select pg_temp.check(not exists (select 1 from jsonb_array_elements(public.api_events_search('{"city": "tbilisi"}')->'data') i
  where (i->>'id')::uuid = pg_temp.id('main')), 'cancelled events leave discovery');

-- After the start ---------------------------------------------------------------------------------
reset role;
update events set start_at = now() - interval '10 minutes', end_at = now() + interval '1 hour' where id = pg_temp.id('small');
select pg_temp.act_as((select id from t where name = 'host'));
select pg_temp.check(pg_temp.err(pg_temp.patch('small', '{"description": "Late change after the start time."}')) = 'EVENT_STARTED',
  'no edits after start');
select pg_temp.check(public.api_event_cancel(pg_temp.id('small'), 'Rain')->'data'->>'status' = 'cancelled', 'cancel still allowed after start');

-- Drafts are deleted ------------------------------------------------------------------------------
select pg_temp.check(public.api_event_delete(pg_temp.id('incomplete'))->'data'->>'deleted' = 'true', 'delete a draft');
select pg_temp.check(not exists (select 1 from events where id = pg_temp.id('incomplete')), 'the draft is gone');
select pg_temp.check(pg_temp.err(public.api_event_cancel(
    (pg_temp.create('{"title": "Another idea"}')->'data'->>'id')::uuid, 'x')) = 'EVENT_IS_DRAFT', 'drafts are not cancelled');

-- Hosting list ------------------------------------------------------------------------------------
select pg_temp.check((select bool_and(i->>'status' in ('draft', 'published')) and count(*) > 0
    from jsonb_array_elements(public.api_me_events('hosting')->'data') i), 'hosting lists drafts and upcoming events');
select pg_temp.check(pg_temp.err(public.api_me_events('archive')) = 'VALIDATION', 'unknown sections are rejected');

-- Publication limit -------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'busy'));
select pg_temp.check(bool_and(public.api_event_publish((pg_temp.create(pg_temp.valid())->'data'->>'id')::uuid, null) ? 'data'),
  'five publications a day are fine') from generate_series(1, 5);
select pg_temp.check(pg_temp.err(public.api_event_publish((pg_temp.create(pg_temp.valid())->'data'->>'id')::uuid, null)) = 'RATE_LIMITED',
  'the sixth is refused');

rollback;
