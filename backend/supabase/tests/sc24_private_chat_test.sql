-- Tickets 24 and 25 database tests: private chats between the host and a member, editing own
-- messages and reactions.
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
create function pg_temp.say(who text, ev text, body text, member text default null) returns jsonb language sql as $$
  select pg_temp.as_(who); select public.api_event_message_send(pg_temp.ev(ev), body, gen_random_uuid(), pg_temp.u(member))
$$;
create function pg_temp.dm(ev text, member text) returns jsonb language sql as $$
  select public.api_event_messages(pg_temp.ev(ev), null, null, 30, pg_temp.u(member))
$$;
create function pg_temp.cards(ev text) returns text language sql as $$
  select string_agg(coalesce(split_part(c->'peer'->>'display_name', ' ', 1), 'group') || ':' || (c->>'unread_count'), ',' order by c->'peer'->>'display_name' nulls first)
  from jsonb_array_elements(public.api_me_chats()->'data') c where c->>'event_id' = pg_temp.ev(ev)::text
$$;
create function pg_temp.pushes(who text) returns bigint language sql security definer as $$
  select count(*) from public.outbox where payload->>'user_id' = pg_temp.u(who)::text and payload->>'type' = 'chat_activity' $$;
create function pg_temp.react_n(body text) returns bigint language sql security definer as $$
  select count(*) from public.message_reactions r join public.messages m on m.id = r.message_id where m.body = $1 $$;
-- Bodies (or '-' for a tombstone, '#code' for system) of the caller's page, oldest first.
create function pg_temp.bodies(page jsonb) returns text language sql as $$
  select coalesce(string_agg(case when (m->>'removed')::boolean then '-' when m->>'kind' = 'system' then '#' || (m->>'body')
    else m->>'body' end, ',' order by (m->>'sequence')::bigint), '') from jsonb_array_elements(page->'data') m
$$;
create function pg_temp.chat(ev text) returns jsonb language sql as $$
  select c from jsonb_array_elements(public.api_me_chats()->'data') c where c->>'event_id' = pg_temp.ev(ev)::text
$$;
-- Test-side lookups by text: members themselves may not read message text from the table.
create function pg_temp.mid(body text) returns uuid language sql security definer as $$
  select id from public.messages where messages.body = $1 limit 1 $$;
create function pg_temp.seq(body text) returns bigint language sql security definer as $$
  select sequence from public.messages where messages.body = $1 limit 1 $$;
create function pg_temp.n(body text) returns bigint language sql security definer as $$
  select count(*) from public.messages where messages.body = $1 $$;
create function pg_temp.removed(id uuid) returns boolean language sql security definer as $$
  select body is null and removed_at is not null from public.messages where messages.id = $1 $$;
grant execute on all functions in schema pg_temp to anon, authenticated;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc24.test'
from unnest(array['host', 'ann', 'bob', 'cat']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc24.test';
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
select pg_temp.publish('game', 48);
select pg_temp.join_('ann', 'game');
select pg_temp.join_('bob', 'game');
\o

-- Ticket 24: private chats ---------------------------------------------------------------------
\o /dev/null
select pg_temp.say('host', 'game', 'Hi all');
select pg_temp.say('host', 'game', 'Ann, bring the ball?', 'ann');
\o
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.bodies(pg_temp.dm('game', 'ann')) = 'Ann, bring the ball?', 'the member reads her private chat');
select pg_temp.check(pg_temp.bodies(public.api_event_messages(pg_temp.ev('game'))) = 'Hi all',
  'private messages stay out of the event chat');
select pg_temp.check(pg_temp.cards('game') = 'group:1,Host:1', 'the chat list has the event chat and the private chat with its own count');
select pg_temp.as_('bob');
select pg_temp.check(pg_temp.err(pg_temp.dm('game', 'ann')) = 'NOT_FOUND', 'another member cannot open it');
select pg_temp.check(pg_temp.cards('game') = 'group:1', 'another member does not see it in the list');
select pg_temp.check(pg_temp.err(pg_temp.say('bob', 'game', 'Psst', 'ann')) = 'NOT_FOUND',
  'a member cannot write privately to another member');
reset role;
select pg_temp.check(public.chat_unread(pg_temp.ev('game'), pg_temp.u('bob'), 0) = 1, 'other members count only the event chat');
select pg_temp.check(pg_temp.say('ann', 'game', 'Yes!', 'ann') ? 'data', 'the member answers the host');
select pg_temp.as_('host');
select pg_temp.check(pg_temp.bodies(pg_temp.dm('game', 'ann')) = 'Ann, bring the ball?,Yes!', 'the host sees both sides');
select pg_temp.check(pg_temp.cards('game') = 'group:0,Ann:1', 'the host has one private chat per member with messages');
select pg_temp.check(pg_temp.pushes('host') = 1, 'the member''s private answer notifies the host');
select public.api_chat_read(pg_temp.ev('game'), pg_temp.seq('Yes!'), pg_temp.u('ann'));
select pg_temp.check(pg_temp.cards('game') = 'group:0,Ann:0', 'reading the private chat clears its count');
select pg_temp.check(pg_temp.err(pg_temp.say('host', 'game', 'Hey', 'cat')) = 'NOT_FOUND', 'no private chat with a non-member');

-- Realtime rows: only the two people.
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub', pg_temp.u('bob')::text, true);
select pg_temp.check(not exists (select 1 from public.messages where thread_member_id is not null),
  'realtime does not show private rows to others');
select set_config('request.jwt.claim.sub', pg_temp.u('ann')::text, true);
select pg_temp.check((select count(*) from public.messages where thread_member_id is not null) = 2,
  'realtime shows private rows to the member');
reset role;

-- Ticket 25: edit and reactions ------------------------------------------------------------------
select pg_temp.as_('ann');
select pg_temp.check(public.api_message_edit(pg_temp.mid('Yes!'), 'Yes, two balls') #>> '{data,edited}' = 'true',
  'the author edits her message');
select pg_temp.check(pg_temp.bodies(pg_temp.dm('game', 'ann')) = 'Ann, bring the ball?,Yes, two balls', 'the edit is stored');
select pg_temp.check(pg_temp.err(public.api_message_edit(pg_temp.mid('Hi all'), 'Bye')) = 'NOT_FOUND',
  'nobody edits someone else''s message');
select pg_temp.check(pg_temp.err(public.api_message_edit(pg_temp.mid('Yes, two balls'), '')) = 'VALIDATION', 'an empty edit is refused');
select pg_temp.check(public.api_message_react(pg_temp.mid('Hi all'), '👍') #> '{data,reactions}'
  = '[{"emoji": "👍", "count": 1, "mine": true}]', 'a member likes a message');
select public.api_message_react(pg_temp.mid('Hi all'), '🔥');
select pg_temp.check(pg_temp.react_n('Hi all') = 1, 'one reaction per member: a new one replaces the old');
select pg_temp.as_('bob');
select public.api_message_react(pg_temp.mid('Hi all'), '🔥');
select pg_temp.check(public.api_event_messages(pg_temp.ev('game')) #> '{data,0,reactions}'
  = '[{"emoji": "🔥", "count": 2, "mine": true}]', 'reactions are counted per emoji');
select public.api_message_react(pg_temp.mid('Hi all'), null);
select pg_temp.check(pg_temp.react_n('Hi all') = 1, 'null removes my reaction');
select pg_temp.check(pg_temp.err(public.api_message_react(pg_temp.mid('Hi all'), '🍕')) = 'VALIDATION', 'unknown emoji are refused');
select pg_temp.check(pg_temp.err(public.api_message_react(pg_temp.mid('Yes, two balls'), '👍')) = 'NOT_FOUND',
  'no reactions on private messages of others');

reset role;
rollback;
