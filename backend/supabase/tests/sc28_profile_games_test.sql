-- Ticket 28 database tests: a profile's upcoming and past games.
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

create temp table t (name text primary key, id uuid);
create temp table e (name text primary key, id uuid);
grant select, insert on t, e to anon, authenticated;

create function pg_temp.u(name text) returns uuid language sql as $$ select id from t where t.name = $1 $$;
create function pg_temp.ev(name text) returns uuid language sql as $$ select id from e where e.name = $1 $$;
create function pg_temp.as_(name text) returns void language sql as $$ select pg_temp.act_as(pg_temp.u(name)) $$;
create function pg_temp.at(hours numeric) returns text language sql as $$
  select to_char((now() + hours * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;
create function pg_temp.publish(name text, hours numeric) returns uuid language plpgsql as $$
declare id uuid;
begin
  id := (public.api_event_create(jsonb_build_object(
    'title', 'Football ' || name, 'description', 'Friendly five-a-side, all levels welcome.',
    'sport_id', 'football', 'city_id', 'tbilisi', 'auto_accept', true,
    'venue', jsonb_build_object('name', 'Vake Park pitch', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', pg_temp.at(hours), 'end_at', pg_temp.at(hours + 2), 'capacity', 8,
    'event_languages', jsonb_build_array('en'), 'payment_mode', 'free', 'price_minor', 0),
    gen_random_uuid())->'data'->>'id')::uuid;
  perform public.api_event_publish(id, null);
  insert into e values (name, id);
  return id;
end $$;
-- Titles (without "Football ") and roles of one page, in order.
create function pg_temp.games(who text, page_when text, page_cursor text default null) returns text language sql as $$
  select coalesce(string_agg(replace(g->>'title', 'Football ', '') || ':' || (g->>'role'), ',' order by n), '')
  from jsonb_array_elements(public.api_profile_games(pg_temp.u(who), page_when, page_cursor)->'data') with ordinality x(g, n)
$$;
grant execute on all functions in schema pg_temp to anon, authenticated;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc28.test'
from unnest(array['host', 'ann', 'bob', 'cat']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc28.test';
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
select pg_temp.publish('soon', 24);
select pg_temp.publish('later', 72);
select pg_temp.publish('old', 48);
select pg_temp.publish('rained', 30);
select pg_temp.as_('ann');
select pg_temp.publish('mine', 48);
select public.api_event_request(pg_temp.ev(x), null) from unnest(array['soon', 'later', 'old', 'rained']) x;
select pg_temp.as_('host');
select public.api_event_cancel(pg_temp.ev('rained'), 'Rain');
reset role;
update public.events set published_at = now() - interval '4 days', start_at = now() - interval '3 days', end_at = now() - interval '3 days' + interval '2 hours'
where id = pg_temp.ev('old');
-- Ten more past games for paging, one at a time (a host has few open events at once).
select stmt from generate_series(1, 10) i, lateral (values
  (1, format('select pg_temp.as_(%L)', 'host')),
  (2, format('select pg_temp.publish(%L, %s)', 'p' || i, 100 + i)),
  (3, format('select pg_temp.as_(%L)', 'ann')),
  (4, format('select public.api_event_request(pg_temp.ev(%L), null)', 'p' || i)),
  (5, 'reset role'),
  (6, format('update public.events set published_at = now() - interval ''2 days'', start_at = now() - %s * interval ''1 day'', end_at = now() - %s * interval ''1 day'' + interval ''2 hours'' where id = pg_temp.ev(%L)',
    10 + i, 10 + i, 'p' || i))) v(k, stmt)
order by i, k
\gexec
\o

select pg_temp.as_('bob');
select pg_temp.check(pg_temp.games('ann', 'upcoming') = 'soon:participant,mine:host,later:participant',
  'upcoming: hosted and joined games, soonest first, cancelled left out');
select pg_temp.check(pg_temp.games('ann', 'past') = 'old:participant,p1:participant,p2:participant,p3:participant,p4:participant,p5:participant,p6:participant,p7:participant,p8:participant,p9:participant',
  'past: latest first, ten a page');
select pg_temp.check(pg_temp.games('ann', 'past', public.api_profile_games(pg_temp.u('ann'), 'past', null)->>'next_cursor') = 'p10:participant',
  'the next page continues where the first ended');
select pg_temp.check(pg_temp.games('bob', 'upcoming') = '' and pg_temp.games('bob', 'past') = '',
  'someone without games has empty lists');
select pg_temp.check(public.api_profile_games(pg_temp.u('ann'), 'soon', null)->'error'->>'code' = 'VALIDATION',
  'an unknown section is refused');

reset role;
insert into public.blocks (blocker_id, blocked_id) values (pg_temp.u('cat'), pg_temp.u('host'));
select pg_temp.as_('cat');
select pg_temp.check(pg_temp.games('ann', 'upcoming') = 'mine:host',
  'games of a blocked host are left out');
select pg_temp.check(public.api_profile_games(pg_temp.u('host'), 'upcoming', null)->'error'->>'code' = 'NOT_FOUND',
  'a blocked member''s games are not shown at all');

reset role;
rollback;
