-- SC-04 database tests: event search (GET /v1/events) and event details (GET /v1/events/:id).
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

create temp table t (name text primary key, id uuid);
create temp table e (name text primary key, id uuid);
grant select on t, e to anon, authenticated;

-- Event IDs (by fixture name) from a search answer, in answer order.
create function pg_temp.names(answer jsonb) returns text language sql as $$
  select coalesce(string_agg(e.name, ',' order by i.n), '')
  from jsonb_array_elements(case when jsonb_typeof(answer->'data') = 'array' then answer->'data'
    else answer->'data'->'items' end) with ordinality i(item, n)
  join e on e.id = (i.item->>'id')::uuid
$$;
create function pg_temp.search(p jsonb) returns text language sql as $$
  select pg_temp.names(public.api_events_search(p))
$$;
create function pg_temp.action(event_name text) returns text language sql as $$
  select public.api_event_detail((select id from e where name = event_name))->'data'->'viewer'->>'action'
$$;
grant execute on all functions in schema pg_temp to anon, authenticated;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc04.test' from unnest(array[
  'host', 'member', 'viewer', 'unready', 'pending', 'declined', 'blocked']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc04.test';

update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id;
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t where name <> 'unready';
insert into profile_photos (owner_id, storage_key, slot, review_status)
select id, name || '/1', 1, 'approved' from t where name <> 'unready';
insert into blocks values ((select id from t where name = 'blocked'), (select id from t where name = 'host'));

-- name, sport, start (days from now), capacity, beginner, price, languages, lng, lat, status, visibility, waitlist, city
with v(name, sport, days, cap, beginner, price, langs, lng, lat, status, vis, waitlist, city) as (values
  ('soon',      'football',   1.0, 10, true,  0,    array['en'],       44.80, 41.70, 'published', 'visible', false, 'tbilisi'),
  ('tennis',    'tennis',     2.0,  4, false, 2000, array['ru'],       44.75, 41.72, 'published', 'visible', false, 'tbilisi'),
  ('full',      'football',   3.0,  2, false, 0,    array['en'],       44.80, 41.70, 'published', 'visible', false, 'tbilisi'),
  ('waitlist',  'football',   3.5,  2, false, 0,    array['en'],       44.80, 41.70, 'published', 'visible', true,  'tbilisi'),
  ('far',       'football',   4.0, 10, false, 0,    array['en'],       45.20, 41.95, 'published', 'visible', false, 'tbilisi'),
  ('next_week', 'football',  10.0, 10, false, 0,    array['en'],       44.80, 41.70, 'published', 'visible', false, 'tbilisi'),
  ('started',   'football', -0.02, 10, false, 0,    array['en'],       44.80, 41.70, 'published', 'visible', false, 'tbilisi'),
  ('ended',     'football',  -1.0, 10, false, 0,    array['en'],       44.80, 41.70, 'published', 'visible', false, 'tbilisi'),
  ('cancelled', 'football',   1.5, 10, false, 0,    array['en'],       44.80, 41.70, 'cancelled', 'visible', false, 'tbilisi'),
  ('hidden',    'football',   1.5, 10, false, 0,    array['en'],       44.80, 41.70, 'published', 'hidden',  false, 'tbilisi'),
  ('yerevan',   'football',   1.0, 10, false, 0,    array['en'],       44.50, 40.18, 'published', 'visible', false, 'yerevan')
), ins as (
  insert into events (host_id, title, description, sport_id, city_id, venue_name, venue_address, location,
    start_at, end_at, timezone, capacity, beginner_friendly, event_languages, price_minor, currency, payment_mode,
    waitlist_enabled, status, moderation_visibility, published_at, cancelled_at, equipment_notes)
  select (select id from t where name = 'host'), 'Game ' || v.name, 'A friendly game for everyone here',
    v.sport, v.city, 'Pitch', 'Street 1', extensions.st_setsrid(extensions.st_makepoint(v.lng, v.lat), 4326),
    now() + v.days * interval '1 day', now() + v.days * interval '1 day' + interval '2 hours',
    case v.city when 'yerevan' then 'Asia/Yerevan' else 'Asia/Tbilisi' end, v.cap, v.beginner, v.langs, v.price,
    case v.city when 'yerevan' then 'AMD' else 'GEL' end,
    case when v.price = 0 then 'free' else 'pay_organizer' end::payment_mode,
    v.waitlist, v.status::event_status, v.vis::moderation_visibility, now(),
    case when v.status = 'cancelled' then now() end, v.name
  from v
  returning id, equipment_notes)
insert into e select equipment_notes, id from ins;
insert into events (host_id, title, status) values ((select id from t where name = 'host'), 'Draft game', 'draft');
insert into e select 'draft', id from events where title = 'Draft game';

insert into event_memberships (event_id, user_id, role, status)
select e.id, (select id from t where name = 'host'), 'host', 'accepted' from e;
insert into event_memberships (event_id, user_id, status) values
  ((select id from e where name = 'soon'), (select id from t where name = 'member'), 'accepted'),
  ((select id from e where name = 'full'), (select id from t where name = 'member'), 'accepted'),
  ((select id from e where name = 'waitlist'), (select id from t where name = 'member'), 'accepted'),
  ((select id from e where name = 'soon'), (select id from t where name = 'pending'), 'pending'),
  ((select id from e where name = 'soon'), (select id from t where name = 'declined'), 'declined');
insert into event_private (event_id, payment_instructions) values ((select id from e where name = 'soon'), 'SECRET-IBAN');

-- Search: guests -----------------------------------------------------------------------------------
select pg_temp.act_as(null);
select pg_temp.check(pg_temp.search('{"city": "tbilisi"}') = 'soon,tennis,full,waitlist,far',
  'default: next 7 days in the city, upcoming published visible only, ordered by start');
select pg_temp.check(pg_temp.search('{"city": "tbilisi", "view": "map"}') = 'soon,tennis,full,waitlist,far',
  'map gives the same events as the list');
select pg_temp.check(not (public.api_events_search('{"city": "tbilisi", "view": "map"}')->'data'->'capped')::boolean,
  'map says it is not capped');
select pg_temp.check(pg_temp.search('{"city": "yerevan"}') = 'yerevan', 'cities are separate');
select pg_temp.check(not exists (
    select 1 from jsonb_array_elements(public.api_events_search('{"city": "tbilisi"}')->'data') i
    where i ? 'avatars' or i ? 'roster' or i ? 'host' or i::text like '%SECRET%'),
  'guest items have counts only: no avatars, roster, host or private fields');
select pg_temp.check((select (i->>'participant_count')::int = 2 and (i->>'spots_left')::int = 8
    from jsonb_array_elements(public.api_events_search('{"city": "tbilisi"}')->'data') i
    where i->>'id' = (select id::text from e where name = 'soon')),
  'counts include the host and only accepted members');

-- Filters, same answer for list and map
create temp table f (p jsonb, expected text);
grant select on f to anon, authenticated;
insert into f values
  ('{"city": "tbilisi", "sports": ["tennis"]}', 'tennis'),
  ('{"city": "tbilisi", "sports": ["tennis", "football"]}', 'soon,tennis,full,waitlist,far'),
  ('{"city": "tbilisi", "beginner": true}', 'soon'),
  ('{"city": "tbilisi", "price": "paid"}', 'tennis'),
  ('{"city": "tbilisi", "price": "free"}', 'soon,full,waitlist,far'),
  ('{"city": "tbilisi", "language": "ru"}', 'tennis'),
  ('{"city": "tbilisi", "available": true}', 'soon,tennis,far'),
  ('{"city": "tbilisi", "bbox": {"min_lat": 41.6, "min_lng": 44.6, "max_lat": 41.8, "max_lng": 44.9}}', 'soon,tennis,full,waitlist'),
  ('{"city": "tbilisi", "near": {"lat": 41.7, "lng": 44.8, "radius_km": 5}}', 'soon,tennis,full,waitlist'),
  ('{"city": "tbilisi", "near": {"lat": 41.7, "lng": 44.8, "radius_km": 2}}', 'soon,full,waitlist');
select pg_temp.check(pg_temp.search(f.p) = f.expected and pg_temp.search(f.p || '{"view": "map"}') = f.expected,
  'filter ' || f.p::text || ' gives the same events on list and map')
from f;
select pg_temp.check(
  pg_temp.search(format('{"city": "tbilisi", "from": "%s", "to": "%s"}',
    (now() at time zone 'Asia/Tbilisi')::date, (now() at time zone 'Asia/Tbilisi')::date + 30)::jsonb)
    = 'soon,tennis,full,waitlist,far,next_week',
  'a longer date range adds later events');

-- Pagination
select pg_temp.check(public.api_events_search('{"city": "tbilisi", "limit": 2}') ? 'next_cursor'
  and not public.api_events_search('{"city": "tbilisi", "limit": 100}') ? 'next_cursor',
  'next_cursor only when more events remain');
do $$
declare
  answer jsonb := public.api_events_search('{"city": "tbilisi", "limit": 2}');
  all_names text := pg_temp.names(answer);
begin
  while answer ? 'next_cursor' loop
    answer := public.api_events_search(jsonb_build_object('city', 'tbilisi', 'limit', 2, 'cursor', answer->>'next_cursor'));
    all_names := all_names || ',' || pg_temp.names(answer);
  end loop;
  -- Pages may also hold Dev demo events, which names() leaves out.
  perform pg_temp.check(array_to_string(array_remove(string_to_array(all_names, ','), ''), ',') = 'soon,tennis,full,waitlist,far', 'paging by start time and ID returns every event once');
end $$;

-- Validation
select pg_temp.check((public.api_events_search(f.p)->'error'->'field_errors') ? f.field, 'rejects ' || f.p::text)
from (values
  ('{}'::jsonb, 'bbox'),
  ('{"city": "moscow"}', 'city'),
  ('{"city": "tbilisi", "from": "2030-01-01", "to": "2030-04-01"}', 'to'),
  ('{"city": "tbilisi", "from": "2030-01-05", "to": "2030-01-01"}', 'to'),
  ('{"city": "tbilisi", "sports": ["chess"]}', 'sports'),
  ('{"city": "tbilisi", "price": "cheap"}', 'price'),
  ('{"city": "tbilisi", "language": "English"}', 'language'),
  ('{"city": "tbilisi", "bbox": {"min_lat": 41, "min_lng": 44, "max_lat": 44, "max_lng": 45}}', 'bbox'),
  ('{"city": "tbilisi", "bbox": {"min_lat": 42, "min_lng": 44, "max_lat": 41, "max_lng": 45}}', 'bbox'),
  ('{"city": "tbilisi", "near": {"lat": 41.7, "lng": 44.8, "radius_km": 3}}', 'near'),
  ('{"city": "tbilisi", "cursor": "not base64!"}', 'cursor')
) f(p, field);

-- Without a city (ticket 20): the map area decides, across cities.
select pg_temp.check((select string_agg(x, ',' order by x) from unnest(string_to_array(
      pg_temp.search('{"bbox": {"min_lat": 39.5, "min_lng": 43.5, "max_lat": 42.5, "max_lng": 46}}'), ',')) x)
    = 'far,full,soon,tennis,waitlist,yerevan',
  'a map area covering both cities shows Tbilisi and Yerevan games');
select pg_temp.check(pg_temp.search('{"bbox": {"min_lat": 40, "min_lng": 44.3, "max_lat": 40.4, "max_lng": 44.7}, "view": "map"}')
    = 'yerevan', 'a map area over Yerevan shows only its games');
select pg_temp.check(pg_temp.search('{"near": {"lat": 40.18, "lng": 44.5, "radius_km": 10}}') = 'yerevan',
  'a distance works without a city');
select pg_temp.check((public.api_events_search('{"bbox": {"min_lat": 10, "min_lng": 10, "max_lat": 80, "max_lng": 80}}')
    ->'error'->'field_errors') ? 'bbox', 'a map area is at most 60° per side');

-- Search: members ----------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check((select jsonb_array_length(i->'avatars') = 2
    from jsonb_array_elements(public.api_events_search('{"city": "tbilisi"}')->'data') i
    where i->>'id' = (select id::text from e where name = 'soon')),
  'members see the avatar stack of accepted members');
select pg_temp.check((select i->'avatars'->0->>'initial' = 'H' and i->'avatars'->0->>'photo_id' is not null
    from jsonb_array_elements(public.api_events_search('{"city": "tbilisi"}')->'data') i
    where i->>'id' = (select id::text from e where name = 'soon')),
  'each avatar carries the photo ID and the first initial, host first');
reset role;
update profile_photos set review_status = 'pending' where owner_id = (select id from t where name = 'member');
select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check((select i->'avatars'->1 = '{"photo_id": null, "initial": "M"}'
    from jsonb_array_elements(public.api_events_search('{"city": "tbilisi"}')->'data') i
    where i->>'id' = (select id::text from e where name = 'soon')),
  'a member without an approved photo shows as an initial only');
reset role;
update profile_photos set review_status = 'approved' where owner_id = (select id from t where name = 'member');
select pg_temp.act_as((select id from t where name = 'blocked'));
select pg_temp.check(pg_temp.search('{"city": "tbilisi"}') = '', 'a blocked host''s events are hidden from the blocker');

-- Details ------------------------------------------------------------------------------------------
select pg_temp.act_as(null);
select pg_temp.check((select d ? 'description' and d->'host' = '{"first_name": "Host"}' and d->'roster' = 'null'
    and d->'viewer'->>'action' = 'sign_in' and d->'viewer'->>'membership_status' is null
    and d->'private' = 'null' and d::text not like '%SECRET%'
    and d::text not like '%' || (select id::text from t where name = 'member') || '%'
    and d::text not like '%' || (select id::text from t where name = 'host') || '%'
  from (select public.api_event_detail((select id from e where name = 'soon'))->'data' d) x),
  'guest details: host first name, no roster, no member IDs, no private fields');
select pg_temp.check(pg_temp.action('ended') = 'ended' and pg_temp.action('cancelled') = 'cancelled',
  'old links to ended and cancelled events show their state');
select pg_temp.check(public.api_event_detail((select id from e where name = n))->'error'->>'code' = 'NOT_FOUND',
  n || ' event answers 404 to guests')
from unnest(array['hidden', 'draft']) n;
select pg_temp.check(public.api_event_detail(gen_random_uuid())->'error'->>'code' = 'NOT_FOUND', 'unknown event answers 404');

select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check((select jsonb_array_length(d->'roster') = 2 and d->'host'->>'id' = (select id::text from t where name = 'host')
    and d->'host' ? 'photo_id' and d::text not like '%SECRET%'
  from (select public.api_event_detail((select id from e where name = 'soon'))->'data' d) x),
  'member details: host profile and accepted roster, still no private fields');
reset role;
update profile_sports set skill_level = 'advanced' where user_id = (select id from t where name = 'host') and sport_id = 'football';
select pg_temp.act_as((select id from t where name = 'viewer'));
select pg_temp.check((select jsonb_agg(r->>'level' order by r->>'role') = '["advanced", null]'
  from jsonb_array_elements(public.api_event_detail((select id from e where name = 'soon'))->'data'->'roster') r),
  'each roster member carries their level in the event sport (ticket 22)');
select pg_temp.check(pg_temp.action(n) = a, n || ' → ' || a)
from (values ('soon', 'request'), ('full', 'full'), ('waitlist', 'join_waitlist'), ('started', 'started'),
  ('ended', 'ended'), ('cancelled', 'cancelled')) v(n, a);

select pg_temp.act_as((select id from t where name = 'host'));
select pg_temp.check(pg_temp.action('soon') = 'manage' and pg_temp.action('draft') = 'manage', 'host → manage, drafts included');
select pg_temp.act_as((select id from t where name = 'member'));
select pg_temp.check(pg_temp.action('soon') = 'open_chat', 'accepted member → open_chat');
select pg_temp.act_as((select id from t where name = 'pending'));
select pg_temp.check(pg_temp.action('soon') = 'pending'
  and public.api_event_detail((select id from e where name = 'soon'))->'data'->'viewer'->>'membership_status' = 'pending',
  'pending request → pending');
select pg_temp.act_as((select id from t where name = 'declined'));
select pg_temp.check(pg_temp.action('soon') = 'unavailable', 'declined → unavailable');
select pg_temp.act_as((select id from t where name = 'unready'));
select pg_temp.check(pg_temp.action('soon') = 'complete_profile', 'incomplete profile → complete_profile');
select pg_temp.act_as((select id from t where name = 'blocked'));
select pg_temp.check(public.api_event_detail((select id from e where name = 'soon'))->'error'->>'code' = 'NOT_FOUND',
  'blocked host''s event answers 404');

rollback;
