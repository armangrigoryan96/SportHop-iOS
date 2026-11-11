-- SC-01 acceptance 2: guest, ordinary member, host and moderator cannot read or write other
-- accounts' private data, directly or through functions. Plain SQL: run with scripts/test-db.sh.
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

create function pg_temp.expect_denied(statement text, what text) returns void language plpgsql as $$
begin
  execute statement;
  raise exception 'FAILED: % (statement was allowed)', what;
exception when insufficient_privilege then
  raise notice 'ok - %', what;
end $$;

create function pg_temp.expect_violation(statement text, what text) returns void language plpgsql as $$
begin
  execute statement;
  raise exception 'FAILED: % (statement was allowed)', what;
exception when check_violation or unique_violation then
  raise notice 'ok - %', what;
end $$;

grant execute on all functions in schema pg_temp to anon, authenticated;

-- Schema-wide guarantees -------------------------------------------------------------------------
select pg_temp.check(
  not exists (
    select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind = 'r' and not c.relrowsecurity),
  'every public table has RLS on');
select pg_temp.check(
  not exists (
    select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace, unnest(array['anon', 'authenticated']) r
    where n.nspname = 'public' and c.relkind = 'r'
      and has_table_privilege(r, c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')),
  'guests and members have no direct privilege on any public table');
select pg_temp.check(
  not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
      and not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')),
  'every security-definer function has a fixed search path');
select pg_temp.check(
  (select array_agg(p.proname::text order by p.proname)
   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and has_function_privilege('anon', p.oid, 'EXECUTE'))
  = array['api_config', 'api_event_detail', 'api_event_summary', 'api_events_search', 'api_record_analytics'],
  'guests can call only the allowlisted functions');
select pg_temp.check(
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname like 'actor\_%'
     and (has_function_privilege('anon', p.oid, 'EXECUTE')
       or has_function_privilege('authenticated', p.oid, 'EXECUTE'))) = 0,
  'authorization helpers are not callable by clients');
-- Dev may hold demo events from scripts/seed-dev-events.sql; migrations themselves seed none.
select pg_temp.check((select count(*) from events where host_id not in (
    select id from auth.users where email like '%@demo.sporthop.test')) = 0
  and (select count(*) from venues) = 0,
  'no events or venues are seeded');
select pg_temp.check(
  (select count(*) from pg_indexes where schemaname = 'public'
    and indexname in ('events_location', 'venues_location')
    and indexdef like '%USING gist%') = 2,
  'event and venue locations have GiST indexes');
select pg_temp.check(
  (select count(*) from pg_indexes where schemaname = 'public'
    and indexname in ('events_start', 'events_city_status_start', 'events_status', 'event_memberships_event_status')) = 4,
  'event start, city, status and membership indexes exist');

-- Fixtures ----------------------------------------------------------------------------------------
create temp table t (name text primary key, id uuid);
grant select on t to anon, authenticated;

insert into auth.users (id, email)
select gen_random_uuid(), name || '@example.test' from unnest(array[
  'host', 'member', 'pending', 'removed', 'stranger', 'moderator', 'suspended', 'blocker']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@example.test';

update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = 'v', privacy_version = 'v', guidelines_version = 'v', guidelines_shown_at = now()
where user_id in (select id from t);
update account_private set account_state = 'suspended' where user_id = (select id from t where name = 'suspended');
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi'
from t where p.id = t.id;
insert into staff_roles (user_id, role) select id, 'moderator' from t where name = 'moderator';

create temp table e (name text primary key, id uuid);
grant select on e to anon, authenticated;
with ins as (
  insert into events (host_id, title, description, sport_id, city_id, venue_name, venue_address, location,
    start_at, end_at, timezone, capacity, event_languages, price_minor, currency, payment_mode, status, published_at)
  select (select id from t where name = 'host'), 'Sunday football', 'Friendly game for all levels here',
    'football', 'tbilisi', 'Central Pitch', 'Rustaveli 1', 'SRID=4326;POINT(44.8 41.7)'::extensions.geography,
    now() + interval '1 day', now() + interval '1 day 2 hours', 'Asia/Tbilisi', 10, array['en', 'ru'],
    2000, 'GEL', 'pay_organizer', 'published', now()
  returning id)
insert into e select 'open', id from ins;
with ins as (
  insert into events (host_id, title, status)
  values ((select id from t where name = 'host'), 'Secret plan', 'draft') returning id)
insert into e select 'draft', id from ins;
with ins as (
  insert into events (host_id, title, description, sport_id, city_id, venue_name, location, start_at, end_at,
    timezone, event_languages, currency, status, published_at)
  values ((select id from t where name = 'host'), 'Long past game', 'This game ended a long time ago',
    'tennis', 'tbilisi', 'Old Court', 'SRID=4326;POINT(44.8 41.7)', now() - interval '40 days',
    now() - interval '40 days' + interval '1 hour', 'Asia/Tbilisi', array['en'], 'GEL', 'completed', now())
  returning id)
insert into e select 'archived', id from ins;
with ins as (
  insert into events (host_id, title, description, sport_id, city_id, venue_name, location, start_at, end_at,
    timezone, event_languages, currency, status, moderation_visibility, published_at)
  values ((select id from t where name = 'host'), 'Hidden game', 'Moderators hid this event from people',
    'tennis', 'tbilisi', 'Court', 'SRID=4326;POINT(44.8 41.7)', now() + interval '1 day',
    now() + interval '1 day 1 hour', 'Asia/Tbilisi', array['en'], 'GEL', 'published', 'hidden', now())
  returning id)
insert into e select 'hidden', id from ins;

insert into event_private (event_id, payment_instructions, external_group_type, external_group_url)
select id, 'Pay Host in cash', 'telegram', 'https://t.me/sundayfootball' from e where name in ('open', 'archived', 'draft');

insert into event_memberships (event_id, user_id, role, status)
select e.id, t.id, 'host', 'accepted' from e, t where t.name = 'host' and e.name in ('open', 'archived', 'hidden');
insert into event_memberships (event_id, user_id, status)
select e.id, t.id, m.status::membership_status
from (values ('member', 'accepted'), ('pending', 'pending'), ('removed', 'removed'),
  ('suspended', 'accepted'), ('blocker', 'accepted')) m(who, status)
join t on t.name = m.who cross join e where e.name = 'open';
insert into event_memberships (event_id, user_id, status)
select e.id, t.id, 'accepted' from e, t where e.name = 'archived' and t.name = 'member';

insert into payment_records (event_id, participant_id)
select e.id, t.id from e, t where e.name = 'open' and t.name = 'member';
insert into messages (event_id, author_id, body, client_message_id)
select e.id, t.id, 'hello from ' || t.name, gen_random_uuid() from e, t
where e.name = 'open' and t.name in ('host', 'member');
insert into messages (event_id, author_id, removed_at)
select e.id, t.id, now() from e, t where e.name = 'open' and t.name = 'member';
insert into blocks select b.id, m.id from t b, t m where b.name = 'blocker' and m.name = 'member';
insert into reports (reporter_id, target_type, target_id, reason, explanation)
select t.id, 'event', e.id, 'spam', 'looks like spam' from t, e where t.name = 'member' and e.name = 'open';
insert into e select 'report', id from reports;

-- Direct database access --------------------------------------------------------------------------
do $$
declare
  private_table text;
  who uuid;
begin
  foreach who in array array[null, (select id from t where name = 'member'), (select id from t where name = 'host'),
    (select id from t where name = 'moderator')] loop
    perform pg_temp.act_as(who);
    foreach private_table in array array['events', 'event_private', 'event_memberships', 'payment_records',
      'messages', 'chat_reads', 'notifications', 'outbox', 'blocks', 'reports', 'staff_roles',
      'moderation_actions', 'audit_logs', 'deletion_jobs', 'venues', 'account_private', 'profile_photos'] loop
      begin
        -- SC-08 opens content-free columns of messages and memberships to realtime; whole rows stay closed.
        execute format('select * from public.%I limit 1', private_table);
        raise exception 'FAILED: direct read of % was allowed', private_table;
      exception when insufficient_privilege then null;
      end;
    end loop;
    reset role;
  end loop;
  raise notice 'ok - guest, member, host and moderator cannot read tables directly';
end $$;

select pg_temp.act_as((select id from t where name = 'member'));
select pg_temp.expect_denied(format('update public.events set title = ''Hacked title'' where id = %L', (select id from e where name = 'open')),
  'member cannot edit an event directly');
select pg_temp.expect_denied(format('update public.event_memberships set status = ''accepted'' where user_id = %L', (select id from t where name = 'pending')),
  'member cannot accept a request directly');
select pg_temp.expect_denied(format('update public.payment_records set status = ''host_confirmed'' where participant_id = %L', (select id from t where name = 'member')),
  'member cannot confirm their own payment directly');
select pg_temp.expect_denied(format('insert into public.staff_roles (user_id, role) values (%L, ''admin'')', (select id from t where name = 'member')),
  'member cannot assign a staff role');
select pg_temp.act_as((select id from t where name = 'moderator'));
select pg_temp.expect_denied(format('insert into public.staff_roles (user_id, role) values (%L, ''admin'')', (select id from t where name = 'member')),
  'moderator cannot assign a staff role');
select pg_temp.expect_denied(format('delete from public.audit_logs where actor_id = %L', (select id from t where name = 'moderator')),
  'moderator cannot erase the audit log');
reset role;

-- Guest ------------------------------------------------------------------------------------------
select pg_temp.act_as(null);
select pg_temp.check(public.api_event_summary((select id from e where name = 'open')) -> 'data' ->> 'host_first_name' = 'Host',
  'guest sees the first name of the host');
select pg_temp.check((public.api_event_summary((select id from e where name = 'open')) -> 'data' ->> 'participant_count')::int = 4,
  'guest sees an anonymous participant count');
select pg_temp.check(
  public.api_event_summary((select id from e where name = 'open'))::text !~* 'Pay Host|t\.me|Member Person|@example|storage_key',
  'guest summary has no private instructions, group link or roster');
select pg_temp.check(public.api_event_summary((select id from e where name = 'draft')) -> 'error' ->> 'status' = '404',
  'guest gets 404 for a draft');
select pg_temp.check(public.api_event_summary((select id from e where name = 'hidden')) -> 'error' ->> 'status' = '404',
  'guest gets 404 for a hidden event');
select pg_temp.expect_denied(format('select public.api_event_private(%L)', (select id from e where name = 'open')),
  'guest cannot call the private instructions function');
select pg_temp.expect_denied(format('select public.api_event_roster(%L)', (select id from e where name = 'open')),
  'guest cannot call the roster function');
select pg_temp.expect_denied(format('select public.api_event_messages(%L)', (select id from e where name = 'open')),
  'guest cannot call the chat function');
select pg_temp.expect_denied(format('select public.api_mod_read_report(%L)', (select id from e where name = 'report')),
  'guest cannot call the moderator function');
reset role;

-- Accepted member --------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'member'));
select pg_temp.check(public.api_event_private((select id from e where name = 'open')) -> 'data' ->> 'payment_instructions' = 'Pay Host in cash',
  'accepted member reads private instructions');
select pg_temp.check(jsonb_array_length(public.api_event_messages((select id from e where name = 'open')) -> 'data') = 3,
  'accepted member reads the chat, including the tombstone');
select pg_temp.check(
  (select count(*) from jsonb_array_elements(public.api_event_messages((select id from e where name = 'open')) -> 'data') m
   where (m ->> 'removed')::boolean and m -> 'body' is null) = 1,
  'removed message comes back as a tombstone without text');
select pg_temp.check(public.api_event_private((select id from e where name = 'archived')) -> 'error' ->> 'status' = '404',
  'accepted member loses private access 30 days after the event');
select pg_temp.check(public.api_event_private((select id from e where name = 'draft')) -> 'error' ->> 'status' = '404',
  'member cannot read a draft''s private data by changing the ID');
select pg_temp.check(public.api_mod_read_report((select id from e where name = 'report')) -> 'error' ->> 'status' = '404',
  'member gets 404 from the moderator function');
reset role;

-- Request not accepted, removed member and stranger -------------------------------------------------
do $$
declare
  who text;
begin
  foreach who in array array['pending', 'removed', 'stranger'] loop
    perform pg_temp.act_as((select id from t where name = who));
    perform pg_temp.check(public.api_event_private((select id from e where name = 'open')) -> 'error' ->> 'status' = '404',
      who || ' gets 404 for private instructions');
    perform pg_temp.check(public.api_event_messages((select id from e where name = 'open')) -> 'error' ->> 'status' = '404',
      who || ' gets 404 for the chat');
    perform pg_temp.check(public.api_event_summary((select id from e where name = 'draft')) -> 'error' ->> 'status' = '404',
      who || ' gets 404 for someone else''s draft');
    reset role;
  end loop;
end $$;

select pg_temp.act_as((select id from t where name = 'stranger'));
select pg_temp.check(jsonb_array_length(public.api_event_roster((select id from e where name = 'open')) -> 'data') = 4,
  'active adult sees the accepted roster only');
select pg_temp.check(public.api_event_roster((select id from e where name = 'open'))::text !~* 'pending person|removed person|@example|date_of_birth',
  'roster has no pending or removed members, email or DOB');
select pg_temp.check(public.api_event_roster((select id from e where name = 'draft')) -> 'error' ->> 'status' = '404',
  'stranger gets 404 for a draft roster');
reset role;

-- Host -------------------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'host'));
select pg_temp.check(public.api_event_private((select id from e where name = 'draft')) ? 'data',
  'host reads their own draft''s private data');
select pg_temp.check(public.api_event_summary((select id from e where name = 'draft')) -> 'data' ->> 'title' = 'Secret plan',
  'host reads their own draft');
select pg_temp.check(public.api_event_summary((select id from e where name = 'hidden')) ? 'data',
  'host still sees their own hidden event');
select pg_temp.check(public.api_event_private((select id from e where name = 'archived')) -> 'error' ->> 'status' = '404',
  'host also loses private access after the 30-day archive');
reset role;

-- Moderator ---------------------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'moderator'));
select pg_temp.check(public.api_event_private((select id from e where name = 'open')) -> 'error' ->> 'status' = '404',
  'moderator has no general access to private instructions');
select pg_temp.check(public.api_event_messages((select id from e where name = 'open')) -> 'error' ->> 'status' = '404',
  'moderator has no general access to the chat');
select pg_temp.check(public.api_mod_read_report((select id from e where name = 'report')) -> 'data' ->> 'reason' = 'spam',
  'moderator reads a report');
reset role;
select pg_temp.check(
  (select count(*) from audit_logs where action = 'report.read'
    and actor_id = (select id from t where name = 'moderator')) = 1,
  'moderator''s report read is audited');

update account_private set account_state = 'suspended' where user_id = (select id from t where name = 'moderator');
select pg_temp.act_as((select id from t where name = 'moderator'));
select pg_temp.check(public.api_mod_read_report((select id from e where name = 'report')) -> 'error' ->> 'status' = '404',
  'suspended moderator loses case access');
reset role;

-- Suspension and blocks ----------------------------------------------------------------------------
select pg_temp.act_as((select id from t where name = 'suspended'));
select pg_temp.check(public.api_event_private((select id from e where name = 'open')) -> 'error' ->> 'status' = '404',
  'suspended member loses private instructions');
select pg_temp.check(public.api_event_messages((select id from e where name = 'open')) -> 'error' ->> 'status' = '404',
  'suspended member loses the chat');
select pg_temp.check(public.api_event_roster((select id from e where name = 'open')) -> 'error' ->> 'status' = '404',
  'suspended member loses the roster');
reset role;

select pg_temp.act_as((select id from t where name = 'blocker'));
select pg_temp.check(public.api_event_roster((select id from e where name = 'open'))::text !~ 'Member Person',
  'blocked member is hidden from the blocker''s roster');
select pg_temp.check(public.api_event_messages((select id from e where name = 'open'))::text !~ 'hello from member',
  'blocked member''s messages are filtered from the blocker''s chat');
select pg_temp.check((public.api_event_summary((select id from e where name = 'open')) -> 'data' ->> 'participant_count')::int = 4,
  'participant count stays accurate for the blocker');
reset role;

-- Constraints --------------------------------------------------------------------------------------
select pg_temp.expect_violation(format(
  'insert into public.event_private (event_id, external_group_type, external_group_url) values (%L, ''telegram'', ''https://t.me.evil.com/x'')',
  (select id from e where name = 'hidden')), 'lookalike Telegram hostname is rejected');
select pg_temp.expect_violation(format(
  'insert into public.event_private (event_id, external_group_type, external_group_url) values (%L, ''telegram'', ''https://user:pass@t.me/x'')',
  (select id from e where name = 'hidden')), 'group link with embedded credentials is rejected');
select pg_temp.expect_violation(format(
  'insert into public.event_private (event_id, external_group_type, external_group_url) values (%L, ''whatsapp'', ''http://chat.whatsapp.com/abc'')',
  (select id from e where name = 'hidden')), 'group link without HTTPS is rejected');
select pg_temp.expect_violation(format('update public.events set capacity = 51 where id = %L', (select id from e where name = 'open')),
  'capacity above 50 is rejected');
select pg_temp.expect_violation(format('update public.events set capacity = 1 where id = %L', (select id from e where name = 'open')),
  'capacity below 2 is rejected');
select pg_temp.expect_violation(format('update public.events set price_minor = 0 where id = %L', (select id from e where name = 'open')),
  'paid event without a price is rejected');
select pg_temp.expect_violation(format('update public.events set end_at = start_at + interval ''5 minutes'' where id = %L', (select id from e where name = 'open')),
  'event shorter than 15 minutes is rejected');
select pg_temp.expect_violation(format('update public.events set status = ''published'' where id = %L', (select id from e where name = 'draft')),
  'incomplete draft cannot be published');
select pg_temp.expect_violation(format('update public.events set status = ''cancelled'' where id = %L', (select id from e where name = 'open')),
  'cancelled event needs a cancellation time');
select pg_temp.expect_violation(format('insert into public.event_memberships (event_id, user_id) values (%L, %L)',
  (select id from e where name = 'open'), (select id from t where name = 'member')), 'duplicate membership is rejected');
select pg_temp.expect_violation(format('insert into public.event_memberships (event_id, user_id, role, status) values (%L, %L, ''host'', ''accepted'')',
  (select id from e where name = 'open'), (select id from t where name = 'stranger')), 'second host is rejected');
select pg_temp.expect_violation(format('insert into public.blocks values (%L, %L)',
  (select id from t where name = 'member'), (select id from t where name = 'member')), 'blocking yourself is rejected');
select pg_temp.expect_violation(format('insert into public.messages (event_id, author_id, body) values (%L, %L, '''')',
  (select id from e where name = 'open'), (select id from t where name = 'member')), 'empty message is rejected');
select pg_temp.expect_violation(format('insert into public.outbox (dedupe_key, kind) values (''same'', ''push''), (''same'', ''push'')'),
  'duplicate outbox key is rejected');

rollback;
