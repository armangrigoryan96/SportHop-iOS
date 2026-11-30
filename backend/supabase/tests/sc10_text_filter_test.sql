-- SC-10 database tests: text filter (normalization EN/RU, false positives, every write path).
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
grant select, insert on t, e to anon, authenticated, service_role;
create function pg_temp.u(name text) returns uuid language sql as $$ select id from t where t.name = $1 $$;
create function pg_temp.ev(name text) returns uuid language sql as $$ select id from e where e.name = $1 $$;
create function pg_temp.as_(name text) returns void language sql as $$ select pg_temp.act_as(pg_temp.u(name)) $$;
create function pg_temp.at(hours numeric) returns text language sql as $$
  select to_char((now() + hours * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;
create function pg_temp.event_json(title text) returns text language sql as $$
  select jsonb_build_object(
    'title', title, 'description', 'Friendly five-a-side, all levels welcome.',
    'sport_id', 'football', 'city_id', 'tbilisi', 'auto_accept', false,  -- the host approves (ticket 21)
    'venue', jsonb_build_object('name', 'Vake Park pitch', 'address', 'Chavchavadze Ave', 'lat', 41.71, 'lng', 44.75),
    'start_at', pg_temp.at(30), 'end_at', pg_temp.at(32), 'capacity', 8,
    'event_languages', jsonb_build_array('en'), 'payment_mode', 'free', 'price_minor', 0)::text
$$;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- Normalization and rules ------------------------------------------------------------------------
select pg_temp.check(not public.text_allowed('what the fuck') and not public.text_allowed('FUCKING late')
    and not public.text_allowed('fuuuuuck') and not public.text_allowed('ｆｕｃｋ')
    and not public.text_allowed('fu' || chr(8203) || 'ck') and not public.text_allowed('f*ck off, fuck'),
  'EN profanity is caught in caps, endings, stretched, full-width and with invisible characters');
select pg_temp.check(not public.text_allowed('ну ты сука') and not public.text_allowed('СУКА')
    and not public.text_allowed('cукa') and not public.text_allowed('пиздец') and not public.text_allowed('заебал')
    and not public.text_allowed('Ёбаный стыд'),
  'RU profanity is caught in caps, endings and with Latin look-alike letters');
select pg_temp.check(public.text_allowed('Trip to Nigeria and Niger') and public.text_allowed('Scunthorpe United')
    and public.text_allowed('Сукно и скатерть') and public.text_allowed('Еще поиграем в субботу')
    and public.text_allowed('Hello! Football at 7, bring water.') and public.text_allowed('Anna, Иван, Ёлка')
    and public.text_allowed(null) and public.text_allowed(''),
  'ordinary words that contain or resemble a rule are allowed');
select pg_temp.check(not public.text_allowed('http://a.com http://b.com www.c.com')
    and public.text_allowed('Map: https://maps.app/x and chat https://t.me/y')
    and not public.text_allowed('BUY NOW!!!!!!!!!!!!!!!!!!!') and public.text_allowed('Goooooal!'),
  'three links or one character 15 times is spam; two links and a long goal are fine');
update text_filter_rules set enabled = false where value = 'сука';
select pg_temp.check(public.text_allowed('сука'), 'a rule can be switched off without a deploy');
update text_filter_rules set enabled = true where value = 'сука';
do $$
begin
  insert into public.text_filter_rules (kind, value, category) values ('regex', '(unclosed', 'spam');
  raise exception 'FAILED: a broken expression was saved';
exception when invalid_regular_expression then
  raise notice 'ok - a broken expression cannot be saved';
end $$;

-- Every write path ------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc10f.test' from unnest(array['host', 'ann']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc10f.test';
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
select pg_temp.check(pg_temp.refused('select public.api_me_update_profile(''{"about": "я мудак"}'')') = 'about'
    and pg_temp.refused('select public.api_me_update_profile(''{"display_name": "Fuck You"}'')') = 'display_name',
  'profile text is refused per field');
select pg_temp.check(pg_temp.refused('select public.api_me_update_profile(''{"about": "Midfielder, plays on Sundays."}'')') is null,
  'clean profile text is saved');
select pg_temp.check(pg_temp.refused(format('select public.api_event_create(%L::jsonb, gen_random_uuid())', pg_temp.event_json('Fuck this game'))) = 'title',
  'an event title is refused');
insert into e select 'game', (public.api_event_create(pg_temp.event_json('Sunday football')::jsonb, gen_random_uuid())->'data'->>'id')::uuid;
select pg_temp.check(pg_temp.refused(format('select public.api_event_update(%L, %L::jsonb)', pg_temp.ev('game'),
    '{"expected_version": 1, "description": "Only for пидоры, no newbies please ok"}')) = 'description', 'an event description is refused');
select public.api_event_publish(pg_temp.ev('game'), null);
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.refused(format('select public.api_event_request(%L, %L)', pg_temp.ev('game'), 'сука пусти')) = 'note',
  'a join request note is refused');
select public.api_event_request(pg_temp.ev('game'), 'Can I join?');
select pg_temp.as_('host');
select public.api_event_decision(pg_temp.ev('game'), pg_temp.u('ann'), 'accept', null);
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.refused(format('select public.api_event_message_send(%L, %L, gen_random_uuid())', pg_temp.ev('game'), 'ты хуйло')) = 'text'
    and (public.api_event_message_send(pg_temp.ev('game'), 'See you at 7!', gen_random_uuid())->'data'->>'body') = 'See you at 7!',
  'chat messages are filtered; clean ones go through');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.refused(format('select public.api_event_cancel(%L, %L)', pg_temp.ev('game'), 'Rain, and fuck it')) = 'reason',
  'a cancel reason is filtered');
reset role;

-- Text saved before a rule existed never blocks other edits.
update text_filter_rules set enabled = false where value = 'мудак';
update profiles set about = 'мудак' where id = pg_temp.u('ann');
update text_filter_rules set enabled = true where value = 'мудак';
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.refused('select public.api_me_update_profile(''{"neighborhood": "Vake"}'')') is null,
  'unchanged old text is not checked again');
reset role;

rollback;
