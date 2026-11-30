-- SC-08 database tests: chat access, sending and retries, paging, tombstones, read position and
-- mute, read-only archive, system messages, purge and the realtime policies.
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
create function pg_temp.say(who text, ev text, body text, cid uuid default gen_random_uuid()) returns jsonb language sql as $$
  select pg_temp.as_(who); select public.api_event_message_send(pg_temp.ev(ev), body, cid)
$$;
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
select gen_random_uuid(), name || '@sc08.test'
from unnest(array['host', 'ann', 'bob', 'cat', 'dan', 'pend', 'stranger']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc08.test';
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
select pg_temp.publish('other', 72);
select pg_temp.publish('past', 24);
select pg_temp.publish('old', 24);
insert into e values ('draft', (public.api_event_create('{"title": "Draft game"}', gen_random_uuid())->'data'->>'id')::uuid);
select pg_temp.join_('ann', 'game');
select pg_temp.join_('bob', 'game');
select pg_temp.join_('cat', 'game');
select pg_temp.join_('dan', 'game');
select pg_temp.join_('ann', 'other');
select pg_temp.join_('ann', 'past');
select pg_temp.join_('ann', 'old');
select pg_temp.as_('pend'); select public.api_event_request(pg_temp.ev('game'), null);
reset role;
\o

-- Access ------------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.say('host', 'game', 'Bring water')->'data'->>'body' = 'Bring water'
    and (pg_temp.say('ann', 'game', 'On my way')->'data'->>'mine')::boolean,
  'host and accepted members send messages');
do $$
declare who text;
begin
  foreach who in array array['pend', 'stranger'] loop
    perform pg_temp.check(pg_temp.err(pg_temp.say(who, 'game', 'Let me in')) = 'NOT_FOUND'
        and pg_temp.err(public.api_event_messages(pg_temp.ev('game'))) = 'NOT_FOUND'
        and pg_temp.chat('game') is null,
      who || ' can neither read nor send');
  end loop;
end $$;
select pg_temp.as_('bob');
select pg_temp.check(pg_temp.bodies(public.api_event_messages(pg_temp.ev('game'))) = 'Bring water,On my way',
  'a member reads history from publication, oldest first');
select pg_temp.check((select m->'author'->>'display_name' from jsonb_array_elements(public.api_event_messages(pg_temp.ev('game'))->'data') m
    order by (m->>'sequence')::bigint limit 1) = 'Host Person'
    and public.api_event_messages(pg_temp.ev('game'))::text !~ 'client_message_id',
  'messages carry the author''s name; other members'' client IDs are not exposed');
select pg_temp.check(pg_temp.err(public.api_event_messages(pg_temp.ev('draft'))) = 'NOT_FOUND',
  'no chat for someone else''s draft');
reset role;

-- Sending: validation, retries and the rate limit ------------------------------------------------
select pg_temp.check(pg_temp.err(pg_temp.say('ann', 'game', '')) = 'VALIDATION'
    and pg_temp.err(pg_temp.say('ann', 'game', E'  \n ')) = 'VALIDATION'
    and pg_temp.err(pg_temp.say('ann', 'game', repeat('x', 2001))) = 'VALIDATION'
    and pg_temp.say('ann', 'game', repeat('ab ', 666) || 'ab') ? 'data'  -- 2000 characters, no spam shape
    and pg_temp.err((select public.api_event_message_send(pg_temp.ev('game'), 'hi', null))) = 'VALIDATION',
  'text is 1–2000 characters and needs a client_message_id');
select pg_temp.check(
  (select pg_temp.say('ann', 'game', 'Retry me', '00000000-0000-4000-8000-000000000001')->'data'->>'id')
    = (select pg_temp.say('ann', 'game', 'Retry me', '00000000-0000-4000-8000-000000000001')->'data'->>'id')
    and pg_temp.n('Retry me') = 1,
  'a retry with the same client_message_id returns the stored message, no copy');
select pg_temp.check(pg_temp.err(pg_temp.say('ann', 'other', 'Retry me', '00000000-0000-4000-8000-000000000001')) = 'CONFLICT',
  'a client_message_id cannot be reused in another event');
select pg_temp.check(pg_temp.say('ann', 'game', 'Retry me', '00000000-0000-4000-8000-000000000001')->'data'->>'client_message_id'
    = '00000000-0000-4000-8000-000000000001',
  'the author gets their own client_message_id back');
do $$
begin
  for n in 1..16 loop perform pg_temp.say('cat', 'game', 'spam ' || n); end loop;
  perform pg_temp.check(pg_temp.say('cat', 'game', 'spam 17') ? 'data', 'twenty messages a minute are allowed');
  for n in 18..20 loop perform pg_temp.say('cat', 'game', 'spam ' || n); end loop;
  perform pg_temp.check(pg_temp.err(pg_temp.say('cat', 'game', 'spam 21')) = 'RATE_LIMITED', 'the 21st message in a minute is rate limited');
end $$;
reset role;

-- Paging ------------------------------------------------------------------------------------------
select pg_temp.as_('bob');
select pg_temp.check(jsonb_array_length(public.api_event_messages(pg_temp.ev('game'))->'data') = 24
    and public.api_event_messages(pg_temp.ev('game'))->>'next_cursor' is null,
  'fewer than 30 messages: one page, no cursor');
reset role;
insert into messages (event_id, author_id, body)
select pg_temp.ev('other'), pg_temp.u('host'), 'n' || n from generate_series(1, 65) n;
select pg_temp.as_('ann');
select pg_temp.check(
  (select pg_temp.bodies(p) = (select string_agg('n' || n, ',' order by n) from generate_series(36, 65) n)
     and p->>'next_cursor' is not null
   from public.api_event_messages(pg_temp.ev('other')) p),
  'first page is the latest 30, oldest first, with a cursor');
select pg_temp.check(
  (select pg_temp.bodies(public.api_event_messages(pg_temp.ev('other'), (p->>'next_cursor')::bigint))
     = (select string_agg('n' || n, ',' order by n) from generate_series(6, 35) n)
   from public.api_event_messages(pg_temp.ev('other')) p),
  'before= returns the 30 just older');
select pg_temp.check(
  (select pg_temp.bodies(public.api_event_messages(pg_temp.ev('other'), null, pg_temp.seq('n60')))
     = 'n61,n62,n63,n64,n65'),
  'after= returns what was missed, for catching up after a reconnect');
reset role;

-- Tombstones and blocks ---------------------------------------------------------------------------
select pg_temp.as_('ann');
create temp table gone as select pg_temp.mid('On my way') id;
grant select on gone to authenticated;
select pg_temp.check((public.api_message_delete((select id from gone))->'data'->>'removed')::boolean,
  'deleting an own message answers with a tombstone');
select pg_temp.check(pg_temp.removed((select id from gone))
    and (public.api_message_delete((select id from gone))->'data'->>'removed')::boolean,
  'the text is gone from the database; deleting again is harmless');
select pg_temp.check(pg_temp.err(public.api_message_delete(pg_temp.mid('Bring water'))) = 'NOT_FOUND',
  'members cannot delete someone else''s message');
reset role;
select pg_temp.as_('bob');
select pg_temp.check(pg_temp.bodies(public.api_event_messages(pg_temp.ev('game'))) ~ '^Bring water,-,',
  'others see the tombstone in place, without text');
reset role;
insert into blocks (blocker_id, blocked_id) values (pg_temp.u('dan'), pg_temp.u('cat'));
select pg_temp.as_('dan');
select pg_temp.check(pg_temp.bodies(public.api_event_messages(pg_temp.ev('game'))) !~ 'spam'
    and (pg_temp.chat('game')->>'unread_count')::int = 3,
  'the blocker sees neither the blocked member''s messages nor unread counts for them');
reset role;

-- Delete for me ------------------------------------------------------------------------------------
select pg_temp.as_('bob');
select pg_temp.check((public.api_message_hide(pg_temp.mid('Bring water'))->'data'->>'hidden')::boolean,
  'a member hides a message from their own view');
select pg_temp.check((public.api_message_hide(pg_temp.mid('Bring water'))->'data'->>'hidden')::boolean
    and pg_temp.bodies(public.api_event_messages(pg_temp.ev('game'))) !~ 'Bring water',
  'it is gone from their history; repeating is harmless');
select pg_temp.check(pg_temp.err(public.api_message_hide(gen_random_uuid())) = 'NOT_FOUND',
  'hiding an unknown message is 404');
reset role;
select pg_temp.as_('host');
select pg_temp.check(pg_temp.bodies(public.api_event_messages(pg_temp.ev('game'))) ~ '^Bring water',
  'hiding changes nothing for others or the author');
reset role;
select pg_temp.as_('stranger');
select pg_temp.check(pg_temp.err(public.api_message_hide(pg_temp.mid('Bring water'))) = 'NOT_FOUND',
  'outsiders cannot hide (or probe) messages');
reset role;

-- Read position and mute --------------------------------------------------------------------------
select pg_temp.as_('bob');
select pg_temp.check((pg_temp.chat('game')->>'unread_count')::int = 22 and not (pg_temp.chat('game')->>'muted')::boolean,
  'unread counts others'' live messages; tombstones and hidden ones do not count');
select pg_temp.check((public.api_chat_read(pg_temp.ev('game'), (pg_temp.chat('game')->>'last_sequence')::bigint)->'data'->>'unread_count')::int = 0
    and (pg_temp.chat('game')->>'unread_count')::int = 0,
  'marking read through the latest sequence clears the count');
select pg_temp.check((public.api_chat_read(pg_temp.ev('game'), 1)->'data'->>'last_read_sequence')::bigint
    = (pg_temp.chat('game')->>'last_sequence')::bigint
    and (public.api_chat_read(pg_temp.ev('game'), 999999999)->'data'->>'last_read_sequence')::bigint
    = (pg_temp.chat('game')->>'last_sequence')::bigint,
  'the read position never moves back or past the last message');
select pg_temp.check((public.api_chat_mute(pg_temp.ev('game'), true)->'data'->>'muted')::boolean
    and (pg_temp.chat('game')->>'muted')::boolean,
  'mute is stored on the server');
reset role;
select pg_temp.as_('ann');
select pg_temp.check((pg_temp.chat('game')->>'unread_count')::int = 20 and not (pg_temp.chat('game')->>'muted')::boolean,
  'sending marks everything up to the own message read (only Cat''s 20 later ones count); mute is per member');
reset role;
update messages set created_at = now() - interval '1 hour' where event_id = pg_temp.ev('other');
update events set published_at = now() - interval '2 hours' where id in (pg_temp.ev('past'), pg_temp.ev('old'));
select pg_temp.as_('ann');
select pg_temp.check((select string_agg(c->>'title', ',' order by n) from jsonb_array_elements(public.api_me_chats()->'data') with ordinality a(c, n))
    ~ '^Football game,Football other,',
  'chats are listed by most recent activity');
reset role;

-- Removal ----------------------------------------------------------------------------------------
select pg_temp.as_('host');
select public.api_event_decision(pg_temp.ev('game'), pg_temp.u('bob'), 'remove', 'No-show twice') \g /dev/null
select pg_temp.as_('dan');
select public.api_event_leave(pg_temp.ev('game')) \g /dev/null
do $$
declare who text;
begin
  foreach who in array array['bob', 'dan'] loop
    perform pg_temp.check(pg_temp.err(pg_temp.say(who, 'game', 'Still here?')) = 'NOT_FOUND'
        and pg_temp.err(public.api_event_messages(pg_temp.ev('game'))) = 'NOT_FOUND'
        and pg_temp.err(public.api_chat_read(pg_temp.ev('game'), 1)) = 'NOT_FOUND'
        and pg_temp.chat('game') is null,
      who || ' loses reads and sends at once (removed / left)');
  end loop;
end $$;
reset role;
update account_private set account_state = 'suspended' where user_id = pg_temp.u('cat');
select pg_temp.as_('cat');
select pg_temp.check(pg_temp.err(pg_temp.say('cat', 'game', 'hello')) = 'NOT_FOUND'
    and pg_temp.err(public.api_event_messages(pg_temp.ev('game'))) = 'NOT_FOUND',
  'a suspended member loses the chat');
reset role;
update account_private set account_state = 'active' where user_id = pg_temp.u('cat');

-- System messages, read-only archive and purge ----------------------------------------------------
update events set start_at = start_at + interval '1 hour', end_at = end_at + interval '1 hour' where id = pg_temp.ev('game');
select pg_temp.as_('host');
select public.api_event_cancel(pg_temp.ev('other'), 'Pitch closed') \g /dev/null
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.bodies(public.api_event_messages(pg_temp.ev('game'))) ~ '#event_time_changed$'
    and pg_temp.bodies(public.api_event_messages(pg_temp.ev('other'))) ~ '#event_cancelled$'
    and (select m->'author' is null and not (m->>'mine')::boolean from jsonb_array_elements(public.api_event_messages(pg_temp.ev('other'))->'data') m
         where m->>'kind' = 'system'),
  'time changes and cancellation post system messages without an author');
select pg_temp.check(pg_temp.err(pg_temp.say('ann', 'other', 'Refund?')) = 'CHAT_READ_ONLY'
    and (pg_temp.chat('other')->>'read_only')::boolean,
  'a cancelled event''s chat is read-only');
reset role;
insert into messages (event_id, author_id, body) values (pg_temp.ev('past'), pg_temp.u('ann'), 'Before the end');
update events set start_at = now() - interval '3 hours', end_at = now() - interval '1 hour' where id = pg_temp.ev('past');
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(pg_temp.say('ann', 'past', 'Good game')) = 'CHAT_READ_ONLY'
    and public.api_event_messages(pg_temp.ev('past')) ? 'data' and (pg_temp.chat('past')->>'read_only')::boolean,
  'an ended event''s chat stays readable but read-only');
select pg_temp.check(public.api_message_delete(pg_temp.mid('Before the end'))->'data'->>'removed' = 'true',
  'own messages can still be deleted in a read-only chat');
reset role;
insert into messages (event_id, author_id, body) values (pg_temp.ev('old'), pg_temp.u('ann'), 'keep: reported'), (pg_temp.ev('old'), pg_temp.u('ann'), 'purge me');
insert into reports (reporter_id, target_type, target_id, reason)
select pg_temp.u('host'), 'message', id, 'spam' from messages where body = 'keep: reported';
update events set start_at = now() - interval '31 days 2 hours', end_at = now() - interval '31 days' where id = pg_temp.ev('old');
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(public.api_event_messages(pg_temp.ev('old'))) = 'NOT_FOUND' and pg_temp.chat('old') is null,
  'the archive closes 30 days after the end');
reset role;
create temp table purged as select public.purge_expired_chats() n;
select pg_temp.check((select n from purged) = 2
    and not exists (select 1 from messages where body = 'purge me')
    and exists (select 1 from messages where body = 'keep: reported')
    and exists (select 1 from messages where event_id = pg_temp.ev('past')),
  'the worker purges closed chats except reported evidence');

-- Event details ---------------------------------------------------------------------------------
delete from event_private where event_id = pg_temp.ev('game');
select pg_temp.as_('ann');
select pg_temp.check(public.api_event_detail(pg_temp.ev('game'))->'data'->'private'->>'payment_instructions' = '',
  'members get the private block even when the event has no payment details');
reset role;
select pg_temp.as_('stranger');
select pg_temp.check(public.api_event_detail(pg_temp.ev('game'))->'data'->>'private' is null,
  'others still get no private block');
reset role;

-- Realtime policies -------------------------------------------------------------------------------
select pg_temp.as_('ann');
select pg_temp.check((select count(*) from messages where event_id = pg_temp.ev('game'))
    = jsonb_array_length(public.api_event_messages(pg_temp.ev('game'), null, 0, 100)->'data'),
  'a member''s realtime rows match the API');
select pg_temp.check(not exists (select 1 from messages where event_id = pg_temp.ev('old')),
  'closed archives deliver nothing');
select pg_temp.check((select count(*) from event_memberships) = (select count(*) from event_memberships where user_id = pg_temp.u('ann')),
  'members see only their own membership rows');
reset role;
select pg_temp.as_('bob');
select pg_temp.check(not exists (select 1 from messages where event_id = pg_temp.ev('game'))
    and (select status from event_memberships where event_id = pg_temp.ev('game')) = 'removed',
  'a removed member gets no rows on an open socket, only their own status change');
reset role;
select pg_temp.as_('stranger');
select pg_temp.check(not exists (select 1 from messages), 'a stranger gets no realtime rows');
reset role;
create function pg_temp.denied(statement text) returns boolean language plpgsql as $$
begin
  execute statement;
  return false;
exception when insufficient_privilege then return true;
end $$;
grant execute on function pg_temp.denied(text) to authenticated;
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.denied('select body from public.messages')
    and pg_temp.denied('select client_message_id from public.messages')
    and pg_temp.denied('select removal_reason from public.event_memberships')
    and pg_temp.denied('select request_note from public.event_memberships')
    and pg_temp.denied('insert into public.messages (event_id, body) values (gen_random_uuid(), ''x'')')
    and pg_temp.denied('update public.event_memberships set status = ''accepted'''),
  'realtime columns carry no text or private notes; tables stay read-only');
select pg_temp.check(pg_temp.denied('select public.chat_post(gen_random_uuid(), null, ''system'', ''x'', null)')
    and pg_temp.denied('select public.purge_expired_chats()'),
  'internal chat functions are not callable by members');
reset role;
select pg_temp.check((select count(*) from pg_publication_tables where pubname = 'supabase_realtime'
    and tablename in ('messages', 'event_memberships')) = 2,
  'messages and memberships are published for realtime');

rollback;
