-- SC-09 database tests: inbox and read state, settings, device registration, chat activity,
-- reminders and the checks the worker runs before a push.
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

create temp table t (name text primary key, id uuid);
create temp table e (name text primary key, id uuid);
grant select, insert on t, e to anon, authenticated, service_role;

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
create function pg_temp.say(who text, ev text, body text) returns jsonb language sql as $$
  select pg_temp.as_(who); select public.api_event_message_send(pg_temp.ev(ev), body, gen_random_uuid())
$$;
-- Test-side lookups (members can't read these tables).
create function pg_temp.reminders(who text, ev text) returns text language sql security definer as $$
  select coalesce(string_agg(payload->>'slot', ',' order by due_at), '') from public.outbox
  where kind = 'reminder' and state = 'pending' and payload->>'user_id' = pg_temp.u(who)::text
    and payload->>'event_id' = pg_temp.ev(ev)::text $$;
create function pg_temp.inbox(who text, ev text, kind text) returns bigint language sql security definer as $$
  select count(*) from public.notifications where owner_id = pg_temp.u(who) and event_id = pg_temp.ev(ev) and type = kind $$;
create function pg_temp.chat_jobs(who text, ev text) returns bigint language sql security definer as $$
  select count(*) from public.outbox where kind = 'push' and state = 'pending' and payload->>'type' = 'chat_activity'
    and payload->>'user_id' = pg_temp.u(who)::text and payload->>'event_id' = pg_temp.ev(ev)::text $$;
create function pg_temp.job(who text, ev text, k text, slot text default null) returns uuid language sql security definer as $$
  select id from public.outbox where kind = k and payload->>'user_id' = pg_temp.u(who)::text
    and payload->>'event_id' = pg_temp.ev(ev)::text and (slot is null or payload->>'slot' = slot)
  order by created_at desc limit 1 $$;
create function pg_temp.version_of(ev text) returns integer language sql security definer as $$
  select version from public.events where id = pg_temp.ev(ev) $$;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc09.test'
from unnest(array['host', 'ann', 'bob', 'cat', 'late', 'stranger']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc09.test';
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
select pg_temp.publish('game', 30);
select pg_temp.publish('soon', 5);
select pg_temp.publish('now', 1);
select pg_temp.join_('ann', 'game');
select pg_temp.join_('bob', 'game');
select pg_temp.join_('cat', 'game');
select pg_temp.join_('late', 'soon');
select pg_temp.join_('late', 'now');
reset role;

-- Settings ----------------------------------------------------------------------------------------
select pg_temp.as_('ann');
select pg_temp.check(public.api_me_notification_settings()->'data'
    = '{"event_updates": true, "reminders": true, "chat_messages": true}', 'everything is on by default');
select pg_temp.check(public.api_me_update_notification_settings('{"reminders": false}')->'data'
    = '{"event_updates": true, "reminders": false, "chat_messages": true}', 'one setting changes, the rest stay');
select pg_temp.check(pg_temp.err(public.api_me_update_notification_settings('{"marketing": true}')) = 'VALIDATION'
    and pg_temp.err(public.api_me_update_notification_settings('{"reminders": "no"}')) = 'VALIDATION',
  'unknown settings and non-booleans are rejected');
select public.api_me_update_notification_settings('{"reminders": true}');
reset role;
select pg_temp.check(not has_function_privilege('anon', 'public.api_me_notifications(text)', 'execute')
    and not has_function_privilege('anon', 'public.api_me_register_device(text, text, text)', 'execute')
    and not has_function_privilege('authenticated', 'public.push_prepare(uuid)', 'execute'),
  'guests have no inbox; only the worker prepares pushes');

-- Devices -----------------------------------------------------------------------------------------
select pg_temp.as_('ann');
select public.api_me_register_device('install-ann-1', 'ios', 'tok-a');
select public.api_me_register_device('install-ann-1', 'ios', 'tok-a2');
select pg_temp.check(pg_temp.err(public.api_me_register_device('install-ann-2', 'windows', 'x')) = 'VALIDATION'
    and pg_temp.err(public.api_me_register_device('bad id!', 'ios', 'x')) = 'VALIDATION'
    and pg_temp.err(public.api_me_register_device('install-ann-2', 'ios', ' ')) = 'VALIDATION',
  'platform, installation id and token are validated');
reset role;
select pg_temp.check((select token from device_tokens where installation_id = 'install-ann-1') = 'tok-a2'
    and (select count(*) from device_tokens where owner_id = pg_temp.u('ann')) = 1,
  'a rotated token replaces the old one for the same installation');
select pg_temp.as_('bob');
select public.api_me_register_device('install-ann-1', 'ios', 'tok-b');
reset role;
select pg_temp.check((select owner_id from device_tokens where installation_id = 'install-ann-1') = pg_temp.u('bob'),
  'signing in with another account on the same phone moves the installation');
select pg_temp.as_('ann');
select public.api_me_register_device('install-ann-3', 'ios', 'tok-b');
reset role;
select pg_temp.check((select count(*) from device_tokens where token = 'tok-b') = 1
    and (select owner_id from device_tokens where token = 'tok-b') = pg_temp.u('ann'),
  'the same token on a new installation is dropped from the old one');
select pg_temp.as_('ann');
select public.api_me_register_device('install-ann-3', 'ios', 'tok-a3');
reset role;
set local role service_role;
select public.device_token_unregistered('install-ann-3', 'tok-b');
reset role;
select pg_temp.check((select token from device_tokens where installation_id = 'install-ann-3') = 'tok-a3',
  'an outdated unregistered receipt leaves a newer token in place');
set local role service_role;
select public.device_token_unregistered('install-ann-3', 'tok-a3');
reset role;
select pg_temp.check(not exists (select 1 from device_tokens where installation_id = 'install-ann-3'),
  'an unregistered token is removed');
select pg_temp.as_('ann');
select public.api_me_register_device('install-ann-4', 'ios', 'tok-a4');
select pg_temp.check(pg_temp.err(public.api_me_register_device('install-ann-4', 'ios', 'tok-a4')) is null,
  'registering again is idempotent');
reset role;

-- Inbox -------------------------------------------------------------------------------------------
select pg_temp.as_('host');
create temp table host_page as select public.api_me_notifications(null) p;
reset role;
select pg_temp.check((select (p->>'unread_count')::int from host_page) = 5
    and (select jsonb_array_length(p->'data') from host_page) = 5
    and (select p->'data'->0->>'type' from host_page) = 'join_request'
    and (select p->'data'->0->'event'->>'title' from host_page) like 'Football %'
    and not (select p ? 'next_cursor' from host_page),
  'the host sees one join request per request, newest first, with the event');
select pg_temp.as_('ann');
select public.api_event_request(pg_temp.ev('game'), null);
reset role;
select pg_temp.check(pg_temp.inbox('host', 'game', 'join_request') = 3, 'a repeated request adds no inbox item');
select pg_temp.check(pg_temp.inbox('ann', 'game', 'request_accepted') = 1, 'the subject hears about acceptance once');

select pg_temp.as_('host');
select pg_temp.check((public.api_me_notifications_read(array[(select (p->'data'->0->>'id')::uuid from host_page)])
    ->'data'->>'unread_count')::int = 4, 'one item can be marked read');
select pg_temp.check((public.api_me_notifications(null)->'data'->0->>'read_at') is not null, 'its read time is returned');
select pg_temp.check(pg_temp.err(public.api_me_notifications_read(array(select gen_random_uuid() from generate_series(1, 101))))
    = 'VALIDATION', 'at most 100 ids per call');
select pg_temp.check((public.api_me_notifications_read(null)->'data'->>'unread_count')::int = 0, 'read all');
reset role;
select pg_temp.as_('ann');
select pg_temp.check((public.api_me_notifications(null)->>'unread_count')::int > 0, 'read all touches only the caller');
select pg_temp.check(pg_temp.err(public.api_me_notifications('not-a-cursor')) = 'VALIDATION', 'a bad cursor is rejected');
reset role;

insert into notifications (owner_id, event_id, type, created_at)
select pg_temp.u('stranger'), pg_temp.ev('game'), 'event_updated', now() - n * interval '1 minute'
from generate_series(1, 25) n;
select pg_temp.as_('stranger');
create temp table p1 as select public.api_me_notifications(null) p;
create temp table p2 as select public.api_me_notifications((select p->>'next_cursor' from p1)) p;
reset role;
select pg_temp.check((select jsonb_array_length(p->'data') from p1) = 20 and (select jsonb_array_length(p->'data') from p2) = 5
    and not (select p ? 'next_cursor' from p2)
    and not exists (select 1 from jsonb_array_elements((select p->'data' from p1)) a
      join jsonb_array_elements((select p->'data' from p2)) b on a->>'id' = b->>'id'),
  'pages of 20 with a cursor and no overlap');
update events set moderation_visibility = 'hidden' where id = pg_temp.ev('game');
select pg_temp.as_('stranger');
select pg_temp.check((public.api_me_notifications(null)->'data'->0->'event') = 'null', 'a hidden event shows no details');
reset role;
update events set moderation_visibility = 'visible' where id = pg_temp.ev('game');

-- Reminders ---------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.reminders('host', 'game') = '24h,2h' and pg_temp.reminders('ann', 'game') = '24h,2h',
  'host and accepted members get 24 h and 2 h reminders');
select pg_temp.check(pg_temp.reminders('late', 'soon') = '2h' and pg_temp.reminders('late', 'now') = '',
  'a late join gets only the reminders still ahead');
select pg_temp.check((select due_at from outbox where id = pg_temp.job('ann', 'game', 'reminder', '2h'))
    = (select start_at from events where id = pg_temp.ev('game')) - interval '2 hours', 'reminders fall due on time');
select pg_temp.as_('stranger');
select public.api_event_request(pg_temp.ev('game'), null);
reset role;
select pg_temp.check(pg_temp.reminders('stranger', 'game') = '', 'pending requests get no reminders');

select pg_temp.as_('cat');
select public.api_event_leave(pg_temp.ev('game'));
reset role;
select pg_temp.check(pg_temp.reminders('cat', 'game') = '', 'leaving drops the reminders');
select pg_temp.as_('host');
select public.api_event_decision(pg_temp.ev('game'), pg_temp.u('bob'), 'remove', 'Changed the teams');
reset role;
select pg_temp.check(pg_temp.reminders('bob', 'game') = '', 'removal drops the reminders');

create temp table old_job as select pg_temp.job('ann', 'game', 'reminder', '24h') id;
grant select on old_job to service_role;
create temp table old_row as select * from outbox where id = (select id from old_job);
update events set start_at = start_at + interval '1 day', end_at = end_at + interval '1 day' where id = pg_temp.ev('game');
select pg_temp.check(not exists (select 1 from outbox where id = (select id from old_job))
    and pg_temp.reminders('ann', 'game') = '24h,2h'
    and (select payload->>'start' from outbox where id = pg_temp.job('ann', 'game', 'reminder', '24h'))
      = public.ms_epoch((select start_at from events where id = pg_temp.ev('game'))),
  'rescheduling replaces the reminders with ones for the new time');

-- A job for the old time that slipped through is skipped at delivery.
insert into outbox select * from old_row;
set local role service_role;
select pg_temp.check(public.push_prepare((select id from old_job)) = '{"deliver": false, "reason": "not_eligible"}',
  'a reminder for an outdated start time is not delivered');
select pg_temp.check(public.push_prepare(pg_temp.job('ann', 'game', 'reminder', '24h'))->>'deliver' = 'true',
  'a current reminder is delivered');
select public.push_prepare(pg_temp.job('ann', 'game', 'reminder', '24h'));
reset role;
select pg_temp.check(pg_temp.inbox('ann', 'game', 'reminder_24h') = 1, 'a retried reminder adds one inbox item');
select pg_temp.as_('ann');
select public.api_me_update_notification_settings('{"reminders": false}');
reset role;
set local role service_role;
select pg_temp.check(public.push_prepare(pg_temp.job('ann', 'game', 'reminder', '2h')) = '{"deliver": false, "reason": "push_off"}',
  'reminders switched off: no push');
reset role;
select pg_temp.check(pg_temp.inbox('ann', 'game', 'reminder_2h') = 1, 'but the inbox item is still there');

select pg_temp.as_('host');
select public.api_event_cancel(pg_temp.ev('soon'), 'Rain');
reset role;
select pg_temp.check(pg_temp.reminders('late', 'soon') = '' and pg_temp.reminders('host', 'soon') = '',
  'cancelling drops every reminder');
-- The worker already holds the job when the member is removed.
update outbox set state = 'processing' where id = pg_temp.job('ann', 'game', 'reminder', '2h');
update event_memberships set status = 'removed' where event_id = pg_temp.ev('game') and user_id = pg_temp.u('ann');
set local role service_role;
select pg_temp.check(public.push_prepare(pg_temp.job('ann', 'game', 'reminder', '2h')) = '{"deliver": false, "reason": "not_eligible"}',
  'a member removed after scheduling gets no reminder');
reset role;
update event_memberships set status = 'accepted' where event_id = pg_temp.ev('game') and user_id = pg_temp.u('ann');

-- Event pushes ------------------------------------------------------------------------------------
set local role service_role;
create temp table accepted_push as select public.push_prepare(pg_temp.job('ann', 'game', 'push')) p;
reset role;
select pg_temp.check((select p->>'deliver' from accepted_push) = 'true'
    and (select array_agg(k order by k) from accepted_push, jsonb_object_keys(p) k)
      = array['deliver', 'event_id', 'title', 'tokens', 'type']
    and (select p->'tokens'->0->>'token' from accepted_push) = 'tok-a4',
  'a push carries only type, event, title and the owner''s tokens');
create function pg_temp.edit(notes text) returns jsonb language sql as $$
  select public.api_event_update(pg_temp.ev('game'), jsonb_build_object('equipment_notes', notes,
    'expected_version', pg_temp.version_of('game'))) $$;
grant execute on function pg_temp.edit(text) to authenticated;
select pg_temp.as_('host');
select pg_temp.check(pg_temp.err(pg_temp.edit('Bring both shirts')) is null and pg_temp.err(pg_temp.edit('Bring a white shirt')) is null,
  'two edits');
reset role;
create temp table updates as select id, (payload->>'version')::int v from outbox
  where payload->>'type' = 'event_updated' and payload->>'user_id' = pg_temp.u('ann')::text;
grant select on updates to service_role;
set local role service_role;
select pg_temp.check((select count(*) from updates) = 2
    and public.push_prepare((select id from updates order by v limit 1))->>'reason' = 'not_eligible'
    and public.push_prepare((select id from updates order by v desc limit 1))->>'deliver' = 'true',
  'an update push is skipped when a newer one is queued');
reset role;
update account_private set account_state = 'suspended' where user_id = pg_temp.u('ann');
set local role service_role;
select pg_temp.check(public.push_prepare(pg_temp.job('ann', 'game', 'push'))->>'reason' = 'not_eligible',
  'a suspended account gets no pushes');
reset role;
update account_private set account_state = 'active' where user_id = pg_temp.u('ann');

-- Chat activity -----------------------------------------------------------------------------------
select pg_temp.join_('cat', 'game');
select pg_temp.as_('cat');
select public.api_chat_mute(pg_temp.ev('game'), true);
reset role;
select pg_temp.say('ann', 'game', 'Who brings the ball?');
select pg_temp.say('ann', 'game', 'I can bring one');
reset role;
select pg_temp.check(pg_temp.inbox('host', 'game', 'chat_activity') = 1 and pg_temp.chat_jobs('host', 'game') = 1,
  'messages within a minute: one inbox item and one push');
select pg_temp.check((select due_at from outbox where payload->>'type' = 'chat_activity' and payload->>'user_id' = pg_temp.u('host')::text)
    = now() + interval '60 seconds', 'the chat push waits a minute to gather more messages');
select pg_temp.check(pg_temp.inbox('ann', 'game', 'chat_activity') = 0 and pg_temp.chat_jobs('ann', 'game') = 0,
  'the author gets nothing');
select pg_temp.check(pg_temp.inbox('cat', 'game', 'chat_activity') = 0 and pg_temp.chat_jobs('cat', 'game') = 0,
  'a muted chat gets nothing');
select pg_temp.check(pg_temp.inbox('bob', 'game', 'chat_activity') = 0, 'a removed member gets nothing');
select pg_temp.check(not exists (select 1 from outbox where payload::text like '%ball%'),
  'no message text in any job');

create temp table chat_job as select id from outbox where kind = 'push' and payload->>'type' = 'chat_activity'
  and payload->>'user_id' = pg_temp.u('host')::text;
grant select on chat_job to service_role;
set local role service_role;
select pg_temp.check(public.push_prepare((select id from chat_job))->>'type' = 'chat_activity', 'unread chat is pushed');
reset role;
select pg_temp.as_('host');
select public.api_chat_read(pg_temp.ev('game'), (select max(sequence) from messages where event_id = pg_temp.ev('game')));
reset role;
set local role service_role;
select pg_temp.check(public.push_prepare((select id from chat_job))->>'reason' = 'not_eligible',
  'chat already read (open on screen): no push');
reset role;
select pg_temp.check((select read_at from notifications where owner_id = pg_temp.u('host') and type = 'chat_activity') is not null,
  'reading the chat clears its inbox item');
update outbox set state = 'sent' where id = (select id from chat_job);
select pg_temp.say('ann', 'game', 'See you there');
reset role;
select pg_temp.check(pg_temp.inbox('host', 'game', 'chat_activity') = 1
    and (select read_at from notifications where owner_id = pg_temp.u('host') and type = 'chat_activity') is null
    and pg_temp.chat_jobs('host', 'game') = 1,
  'after reading, a new message makes the same item unread again and queues a push');
select pg_temp.as_('host');
select public.api_me_update_notification_settings('{"chat_messages": false}');
reset role;
create temp table chat_job2 as select id from outbox where state = 'pending' and payload->>'type' = 'chat_activity'
  and payload->>'user_id' = pg_temp.u('host')::text;
grant select on chat_job2 to service_role;
set local role service_role;
select pg_temp.check(public.push_prepare((select id from chat_job2))->>'reason' = 'push_off',
  'chat pushes switched off');
reset role;

rollback;
