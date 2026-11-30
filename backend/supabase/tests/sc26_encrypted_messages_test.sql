-- Ticket 26 database tests: the table keeps only the ciphertext the api passes; the plain text is
-- still checked for length and by the word filter.
-- Plain SQL: run with scripts/test-db.sh. Everything is rolled back.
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

-- The API field a statement was refused for, or null when it went through.
create function pg_temp.refused(statement text) returns text language plpgsql as $$
declare field text;
begin
  execute statement;
  return null;
exception when sqlstate 'SH400' then
  get stacked diagnostics field = pg_exception_detail;
  return field;
end $$;

create temp table t (name text primary key, id uuid);
create temp table e (name text primary key, id uuid);
grant select, insert on t, e to anon, authenticated;

create function pg_temp.u(name text) returns uuid language sql as $$ select id from t where t.name = $1 $$;
create function pg_temp.ev(name text) returns uuid language sql as $$ select id from e where e.name = $1 $$;
create function pg_temp.as_(name text) returns void language sql as $$ select pg_temp.act_as(pg_temp.u(name)) $$;
create function pg_temp.at(hours numeric) returns text language sql as $$
  select to_char((now() + hours * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;
-- Shaped like the api's ciphertext: enc1: + base64 of IV, text and tag.
create function pg_temp.sealed(tag text) returns text language sql as $$
  select 'enc1:' || encode(convert_to(rpad(tag, 40, '.'), 'UTF8'), 'base64')
$$;
create function pg_temp.stored(id uuid) returns text language sql security definer as $$
  select body from public.messages where messages.id = $1 $$;
create function pg_temp.n(body text) returns bigint language sql security definer as $$
  select count(*) from public.messages where messages.body = $1 $$;
grant execute on all functions in schema pg_temp to anon, authenticated;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc26.test'
from unnest(array['host', 'ann']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc26.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id;
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t;

\o /dev/null
select pg_temp.as_('host');
insert into e select 'game', (public.api_event_create(jsonb_build_object(
    'title', 'Football game', 'description', 'Friendly five-a-side, all levels welcome.',
    'sport_id', 'football', 'city_id', 'tbilisi', 'auto_accept', true,
    'venue', jsonb_build_object('name', 'Vake Park pitch', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', pg_temp.at(48), 'end_at', pg_temp.at(50), 'capacity', 8,
    'event_languages', jsonb_build_array('en'), 'payment_mode', 'free', 'price_minor', 0),
  gen_random_uuid())->'data'->>'id')::uuid;
select public.api_event_publish(pg_temp.ev('game'), null);
select pg_temp.as_('ann');
select public.api_event_request(pg_temp.ev('game'), null);
\o

create temp table m (name text primary key, id uuid);
grant select, insert on m to authenticated;
insert into m select 'hi', (public.api_event_message_send(pg_temp.ev('game'), 'See you at 7!', gen_random_uuid(), null,
  pg_temp.sealed('one'))->'data'->>'id')::uuid;

select pg_temp.check(pg_temp.stored((select id from m)) = pg_temp.sealed('one') and pg_temp.n('See you at 7!') = 0,
  'the table keeps the ciphertext, never the plain text');
select pg_temp.check(pg_temp.refused(format('select public.api_event_message_send(%L, %L, gen_random_uuid(), null, %L)',
    pg_temp.ev('game'), 'ты хуйло', pg_temp.sealed('two'))) = 'text',
  'the word filter still checks the plain text');
select pg_temp.check(pg_temp.refused(format('select public.api_event_message_send(%L, %L, gen_random_uuid(), null, %L)',
    pg_temp.ev('game'), 'hello', 'hello')) = 'text',
  'a stored form the api could not have made is refused');
select pg_temp.check(public.api_event_message_send(pg_temp.ev('game'), repeat('a', 2001), gen_random_uuid(), null,
    pg_temp.sealed('three'))->'error'->>'code' = 'VALIDATION',
  'the length is checked on the plain text');
select pg_temp.check(public.api_message_edit((select id from m), 'See you at 8!', pg_temp.sealed('four')) #>> '{data,edited}' = 'true'
    and pg_temp.stored((select id from m)) = pg_temp.sealed('four') and pg_temp.n('See you at 8!') = 0,
  'an edit stores the new ciphertext');

reset role;
rollback;
