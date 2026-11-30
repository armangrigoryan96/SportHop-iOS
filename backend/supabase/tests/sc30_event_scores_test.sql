-- Ticket 30 database tests: the host enters the score after the end; members see it with the sides,
-- guests the numbers only; profile games show the score and whether that person won.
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
create function pg_temp.publish(name text, sport text, hours numeric) returns uuid language plpgsql as $$
declare id uuid;
begin
  id := (public.api_event_create(jsonb_build_object(
    'title', initcap(sport) || ' ' || name, 'description', 'Friendly game, all levels welcome.',
    'sport_id', sport, 'city_id', 'tbilisi', 'auto_accept', true,
    'venue', jsonb_build_object('name', 'Vake Park', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', pg_temp.at(hours), 'end_at', pg_temp.at(hours + 2), 'capacity', 4,
    'event_languages', jsonb_build_array('en'), 'payment_mode', 'free', 'price_minor', 0),
    gen_random_uuid())->'data'->>'id')::uuid;
  perform public.api_event_publish(id, null);
  insert into e values (name, id);
  return id;
end $$;
create function pg_temp.ids(variadic names text[]) returns jsonb language sql as $$
  select jsonb_agg(pg_temp.u(n)) from unnest(names) n
$$;
create function pg_temp.score(event text, sets jsonb, a jsonb, b jsonb) returns jsonb language sql as $$
  select public.api_event_score_set(pg_temp.ev(event), sets, a, b)
$$;
create function pg_temp.code(r jsonb) returns text language sql as $$
  select coalesce(r->'error'->>'code', 'ok') || coalesce(':' || (r->'error'->'field_errors')::text, '')
$$;
grant execute on all functions in schema pg_temp to anon, authenticated;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc30.test'
from unnest(array['host', 'ann', 'bob', 'cat', 'out']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc30.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id;
insert into profile_sports select id, s from t, unnest(array['football', 'tennis']) s;
insert into profile_languages select id, 'en' from t;

\o /dev/null
select pg_temp.as_('host');
select pg_temp.publish('doubles', 'tennis', 24);
select pg_temp.publish('match', 'football', 26);
select pg_temp.publish('soon', 'tennis', 48);
select pg_temp.as_('ann');
select public.api_event_request(pg_temp.ev(x), null) from unnest(array['doubles', 'match', 'soon']) x;
select pg_temp.as_('bob');
select public.api_event_request(pg_temp.ev(x), null) from unnest(array['doubles', 'match']) x;
select pg_temp.as_('cat');
select public.api_event_request(pg_temp.ev('doubles'), null);
reset role;
update public.events set published_at = now() - interval '4 days', start_at = now() - interval '3 days',
  end_at = now() - interval '3 days' + interval '2 hours'
where id in (pg_temp.ev('doubles'), pg_temp.ev('match'));
\o

-- Entering ----------------------------------------------------------------------------------------
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.code(pg_temp.score('doubles', '[[6, 3]]', pg_temp.ids('host', 'ann'), pg_temp.ids('bob', 'cat')))
  = 'NOT_FOUND', 'only the host enters the score');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.code(pg_temp.score('soon', '[[6, 3]]', pg_temp.ids('host'), pg_temp.ids('ann')))
  = 'EVENT_NOT_ENDED', 'not before the end');
select pg_temp.check(pg_temp.code(pg_temp.score('doubles', '[]', pg_temp.ids('host', 'ann'), pg_temp.ids('bob', 'cat')))
  = 'VALIDATION:{"sets": "invalid"}', 'at least one set');
select pg_temp.check(pg_temp.code(pg_temp.score('doubles', '[[6,1],[6,1],[6,1],[6,1],[6,1],[6,1]]',
    pg_temp.ids('host', 'ann'), pg_temp.ids('bob', 'cat'))) = 'VALIDATION:{"sets": "invalid"}', 'at most five sets');
select pg_temp.check(pg_temp.code(pg_temp.score('doubles', '[[6, -1]]', pg_temp.ids('host', 'ann'), pg_temp.ids('bob', 'cat')))
  = 'VALIDATION:{"sets": "invalid"}', 'no negative games');
select pg_temp.check(pg_temp.code(pg_temp.score('match', '[[3, 1], [2, 2]]', pg_temp.ids('host', 'ann'), pg_temp.ids('bob')))
  = 'VALIDATION:{"sets": "invalid"}', 'football has one total');
select pg_temp.check(pg_temp.code(pg_temp.score('doubles', '[[6, 3]]', pg_temp.ids('host', 'ann'), pg_temp.ids('ann', 'cat')))
  = 'VALIDATION:{"sides": "invalid"}', 'nobody on both sides');
select pg_temp.check(pg_temp.code(pg_temp.score('doubles', '[[6, 3]]', pg_temp.ids('host', 'out'), pg_temp.ids('bob', 'cat')))
  = 'VALIDATION:{"sides": "invalid"}', 'only players of the event');
select pg_temp.check(pg_temp.code(pg_temp.score('doubles', '[[6, 3]]', '[]', pg_temp.ids('bob', 'cat')))
  = 'VALIDATION:{"sides": "invalid"}', 'both sides have someone');
select pg_temp.check(pg_temp.code(pg_temp.score('doubles', '[[7, 6], [0, 6], [7, 6]]', pg_temp.ids('host', 'ann'), pg_temp.ids('bob', 'cat')))
  = 'ok', 'host enters three sets');
select pg_temp.check(pg_temp.code(pg_temp.score('match', '[[10, 4]]', pg_temp.ids('host', 'ann'), pg_temp.ids('bob')))
  = 'ok', 'host enters a football total');

-- Showing -----------------------------------------------------------------------------------------
select pg_temp.as_('bob');
select pg_temp.check((public.api_event_detail(pg_temp.ev('doubles'))->'data'->'score') @>
    jsonb_build_object('sets', '[[7, 6], [0, 6], [7, 6]]'::jsonb, 'winner', 'a', 'side_b', pg_temp.ids('bob', 'cat')),
  'members see sets, winner and sides');
select pg_temp.act_as(null);
select pg_temp.check((public.api_event_detail(pg_temp.ev('doubles'))->'data'->'score') ?& array['sets', 'winner']
    and not (public.api_event_detail(pg_temp.ev('doubles'))->'data'->'score') ? 'side_a',
  'guests see the numbers without the sides');
select pg_temp.as_('ann');
select pg_temp.check(jsonb_typeof(public.api_event_detail(pg_temp.ev('soon'))->'data'->'score') = 'null',
  'no score yet');
select pg_temp.check((select string_agg(g->>'title' || ':' || coalesce(g->>'result', '-'), ',' order by g->>'title')
    from jsonb_array_elements(public.api_profile_games(pg_temp.u('bob'), 'past')->'data') g)
  = 'Football match:lost,Tennis doubles:lost', 'profile games: the loser');
select pg_temp.check((select string_agg(g->>'result', ',' order by g->>'title')
    from jsonb_array_elements(public.api_profile_games(pg_temp.u('host'), 'past')->'data') g)
  = 'won,won', 'profile games: the winner');

-- Correcting --------------------------------------------------------------------------------------
select pg_temp.as_('host');
select pg_temp.score('match', '[[4, 4]]', pg_temp.ids('host', 'ann'), pg_temp.ids('bob')) \g /dev/null
select pg_temp.as_('ann');
select pg_temp.check((select g->>'result' from jsonb_array_elements(public.api_profile_games(pg_temp.u('ann'), 'past')->'data') g
    where g->>'title' = 'Football match') = 'draw', 'a corrected score; a draw');
select pg_temp.check((select g->>'result' from jsonb_array_elements(public.api_profile_games(pg_temp.u('ann'), 'past')->'data') g
    where g->>'title' = 'Tennis doubles') = 'won', 'won by sets, not by games');
select pg_temp.as_('host');
select public.api_event_score_delete(pg_temp.ev('match')) \g /dev/null
select pg_temp.check(jsonb_typeof(public.api_event_detail(pg_temp.ev('match'))->'data'->'score') = 'null',
  'the host removes the score');

rollback;
