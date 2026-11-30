-- SC-10 database tests: moderator tools (access, queue, case, decisions, audit).
-- Plain SQL: run with scripts/test-db.sh. Everything is rolled back.
\set ON_ERROR_STOP on
\o /dev/null
begin;

create function pg_temp.check(ok boolean, what text) returns void language plpgsql as $$
begin
  if ok is not true then raise exception 'FAILED: %', what; end if;
  raise notice 'ok - %', what;
end $$;

-- aal2 means the session passed the second factor (TOTP).
create function pg_temp.act_as(uid uuid, aal text default 'aal1') returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(uid::text, ''), true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', uid, 'aal', aal)::text, true);
  if uid is null then set local role anon; else set local role authenticated; end if;
end $$;

create temp table t (name text primary key, id uuid);
create temp table e (name text primary key, id uuid);
create temp table x (name text primary key, id uuid);
grant select, insert on t, e, x to anon, authenticated, service_role;

create function pg_temp.u(name text) returns uuid language sql as $$ select id from t where t.name = $1 $$;
create function pg_temp.ev(name text) returns uuid language sql as $$ select id from e where e.name = $1 $$;
create function pg_temp.id(name text) returns uuid language sql as $$ select id from x where x.name = $1 $$;
create function pg_temp.as_(name text) returns void language sql as $$ select pg_temp.act_as(pg_temp.u(name)) $$;
create function pg_temp.as_mod() returns void language sql as $$ select pg_temp.act_as(pg_temp.u('mod'), 'aal2') $$;
create function pg_temp.err(answer jsonb) returns text language sql as $$ select answer->'error'->>'code' $$;
create function pg_temp.at(hours numeric) returns text language sql as $$
  select to_char((now() + hours * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;
create function pg_temp.publish(host text, name text, hours numeric) returns uuid language plpgsql as $$
declare id uuid;
begin
  perform pg_temp.as_(host);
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
create function pg_temp.request_(who text, ev text) returns void language sql as $$
  select pg_temp.as_(who); select public.api_event_request(pg_temp.ev(ev), null);
$$;
create function pg_temp.accept_(host text, who text, ev text) returns void language sql as $$
  select pg_temp.request_(who, ev);
  select pg_temp.as_(host); select public.api_event_decision(pg_temp.ev(ev), pg_temp.u(who), 'accept', null);
$$;
create function pg_temp.status(who text, ev text) returns text language sql security definer as $$
  select status::text from public.event_memberships where user_id = pg_temp.u(who) and event_id = pg_temp.ev(ev) $$;
create function pg_temp.event_row(ev text) returns public.events language sql security definer as $$
  select * from public.events where id = pg_temp.ev(ev) $$;
create function pg_temp.state(who text) returns text language sql security definer as $$
  select account_state::text from public.account_private where user_id = pg_temp.u(who) $$;
create function pg_temp.report_state(rid uuid) returns text language sql security definer as $$
  select state::text from public.reports where id = rid $$;
create function pg_temp.actions(what text) returns bigint language sql security definer as $$
  select count(*) from public.moderation_actions where action = what and moderator_id = pg_temp.u('mod') $$;
create function pg_temp.audits(what text) returns bigint language sql security definer as $$
  select count(*) from public.audit_logs where action = what and actor_id = pg_temp.u('mod') $$;
create function pg_temp.notified(who text, ev text, kind text) returns boolean language sql security definer as $$
  select exists (select 1 from public.notifications where owner_id = pg_temp.u(who) and event_id = pg_temp.ev(ev) and type = kind) $$;
create function pg_temp.read_audited(target uuid) returns boolean language sql security definer as $$
  select exists (select 1 from public.audit_logs where action = 'admin.read' and target_id = target) $$;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- Fixtures ----------------------------------------------------------------------------------------
insert into auth.users (id, email)
select gen_random_uuid(), name || '@sc10m.test'
from unnest(array['host', 'ann', 'bob', 'cat', 'mod', 'stranger']) name;
insert into t select split_part(email, '@', 1), id from auth.users where email like '%@sc10m.test';
update account_private set account_state = 'active', date_of_birth = '1990-01-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from t);
update profiles p set display_name = initcap(t.name) || ' Person', home_city_id = 'tbilisi', onboarding_state = 'complete'
from t where p.id = t.id;
insert into profile_sports select id, 'football' from t;
insert into profile_languages select id, 'en' from t;
insert into profile_photos (owner_id, storage_key, slot, review_status) select id, name || '/1', 1, 'approved' from t;
insert into staff_roles (user_id, role) values (pg_temp.u('mod'), 'moderator');

select pg_temp.publish('host', 'game', 30);
select pg_temp.publish('ann', 'anns', 40);
select pg_temp.publish('host', 'past', 50);
select pg_temp.accept_('host', 'ann', 'game');
select pg_temp.accept_('host', 'bob', 'game');
select pg_temp.accept_('ann', 'bob', 'anns');
select pg_temp.request_('cat', 'anns');
select pg_temp.accept_('host', 'ann', 'past');
reset role;
update events set start_at = now() - interval '9 days 2 hours', end_at = now() - interval '9 days' where id = pg_temp.ev('past');

select pg_temp.as_('bob');
insert into x select 'msg', (public.api_event_message_send(pg_temp.ev('game'), 'buy cheap followers here', gen_random_uuid())->'data'->>'id')::uuid;
select pg_temp.as_('host');
insert into x select 'msg_report', (public.api_report_create('message', pg_temp.id('msg'), 'spam', 'ads')->'data'->>'id')::uuid;
select pg_temp.as_('bob');
insert into x select 'user_report', (public.api_report_create('user', pg_temp.u('ann'), 'harassment', 'rude')->'data'->>'id')::uuid;
reset role;

-- Access ------------------------------------------------------------------------------------------
select pg_temp.as_('stranger');
select pg_temp.check(pg_temp.err(public.api_admin_me()) = 'FORBIDDEN'
    and pg_temp.err(public.api_admin_reports(null)) = 'FORBIDDEN'
    and pg_temp.err(public.api_admin_report(pg_temp.id('msg_report'))) = 'FORBIDDEN'
    and pg_temp.err(public.api_admin_user_suspend(pg_temp.u('ann'), null, 'x')) = 'FORBIDDEN',
  'members cannot reach moderator tools');
select pg_temp.act_as(pg_temp.u('stranger'), 'aal2');
select pg_temp.check(pg_temp.err(public.api_admin_me()) = 'FORBIDDEN', 'a second factor alone does not make a moderator');
select pg_temp.as_('mod');
select pg_temp.check(pg_temp.err(public.api_admin_me()) = 'FORBIDDEN'
    and pg_temp.err(public.api_admin_message_remove(pg_temp.id('msg'), null, 'spam')) = 'FORBIDDEN',
  'moderators without a second factor are refused');
select pg_temp.as_mod();
select pg_temp.check(public.api_admin_me()->'data'->>'role' = 'moderator'
    and (public.api_admin_me()->'data'->>'open_reports')::int >= 2, 'a moderator with a second factor gets in');
reset role;
update account_private set account_state = 'suspended' where user_id = pg_temp.u('mod');
select pg_temp.as_mod();
select pg_temp.check(pg_temp.err(public.api_admin_me()) = 'FORBIDDEN', 'a suspended moderator is refused');
reset role;
update account_private set account_state = 'active' where user_id = pg_temp.u('mod');

-- Queue and case ----------------------------------------------------------------------------------
select pg_temp.as_mod();
select pg_temp.check((select array_agg(r->>'id' order by o) from jsonb_array_elements(public.api_admin_reports(null)->'data')
      with ordinality q(r, o) where r->>'id' in (pg_temp.id('user_report')::text, pg_temp.id('msg_report')::text))
      = array[pg_temp.id('user_report')::text, pg_temp.id('msg_report')::text],
  'the urgent report comes first, even if newer');
select pg_temp.check(pg_temp.err(public.api_admin_reports('junk')) = 'VALIDATION', 'unknown queue states are rejected');
select pg_temp.check((select r->>'label' from jsonb_array_elements(public.api_admin_reports(null)->'data') r
      where r->>'id' = pg_temp.id('msg_report')::text) = 'buy cheap followers here',
  'the queue shows what was reported');
create temp table c as select public.api_admin_report(pg_temp.id('msg_report'))->'data' d;
select pg_temp.check((select d->'evidence'->>'body' from c) = 'buy cheap followers here'
    and (select d->'target'->>'removed' from c) = 'false'
    and (select d->>'state' from c) = 'in_review'
    and (select d->'reporter'->>'display_name' from c) = 'Host Person',
  'the case shows evidence, the target now and the reporter; opening it puts it in review');
select pg_temp.check(pg_temp.read_audited(pg_temp.id('msg_report')), 'reading a case is audited');
select pg_temp.check(pg_temp.err(public.api_admin_report(gen_random_uuid())) = 'NOT_FOUND', 'unknown cases are not found');

-- Decisions ---------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.err(public.api_admin_message_remove(pg_temp.id('msg'), null, '  ')) = 'VALIDATION'
    and pg_temp.err(public.api_admin_message_remove(pg_temp.id('msg'), gen_random_uuid(), 'spam')) = 'NOT_FOUND',
  'a decision needs a reason and an existing report');
select pg_temp.check(public.api_admin_message_remove(pg_temp.id('msg'), pg_temp.id('msg_report'), 'spam')->'data'->>'removed' = 'true'
    and public.api_admin_message_remove(pg_temp.id('msg'), pg_temp.id('msg_report'), 'spam')->'data'->>'removed' = 'true'
    and pg_temp.actions('message_remove') = 1 and pg_temp.audits('admin.message_remove') = 1,
  'removing a message is recorded once, even when repeated');
select pg_temp.as_('ann');
select pg_temp.check(public.api_event_messages(pg_temp.ev('game'), null, null)->'data'->0->>'removed' = 'true',
  'members see the message as removed');
select pg_temp.as_mod();
select pg_temp.check(pg_temp.err(public.api_admin_report_update(pg_temp.id('msg_report'), 'note', '')) = 'VALIDATION'
    and public.api_admin_report_update(pg_temp.id('msg_report'), 'note', 'checked chat')->'data'->>'state' = 'in_review'
    and public.api_admin_report_update(pg_temp.id('msg_report'), 'close', 'removed')->'data'->>'state' = 'closed'
    and public.api_admin_report_update(pg_temp.id('msg_report'), 'close', null)->'data'->>'state' = 'closed'
    and pg_temp.actions('report_close') = 1,
  'a case gets notes and is closed once');
select pg_temp.as_('host');
select pg_temp.check(public.api_me_reports()->'data'->0->>'state' = 'closed', 'the reporter sees the case closed');
select pg_temp.as_mod();
select pg_temp.check(jsonb_array_length(public.api_admin_report(pg_temp.id('msg_report'))->'data'->'actions') = 3
    and public.api_admin_report(pg_temp.id('msg_report'))->'data'->'actions'->0->'moderator'->>'display_name' = 'Mod Person',
  'the case lists who did what');
select pg_temp.check(public.api_admin_report_update(pg_temp.id('msg_report'), 'reopen', null)->'data'->>'state' = 'in_review',
  'a closed case can be reopened');

-- Hide and unhide an event.
select pg_temp.check(public.api_admin_event_visibility(pg_temp.ev('game'), true, null, 'misleading')->'data'->>'visibility' = 'hidden',
  'an event can be hidden');
select pg_temp.as_('stranger');
select pg_temp.check(pg_temp.err(public.api_event_detail(pg_temp.ev('game'))) = 'NOT_FOUND', 'a hidden event is gone for members');
select pg_temp.as_('host');
select pg_temp.check(public.api_event_detail(pg_temp.ev('game'))->'data'->>'id' is not null, 'the host still sees it');
select pg_temp.as_mod();
select pg_temp.check(public.api_admin_event_visibility(pg_temp.ev('game'), false, null, 'fixed')->'data'->>'visibility' = 'visible'
    and pg_temp.actions('event_hide') = 1 and pg_temp.actions('event_unhide') = 1, 'and shown again');

-- Attendance correction, outside the host's 7-day window.
select pg_temp.check(pg_temp.err(public.api_admin_attendance(pg_temp.ev('game'), pg_temp.u('ann'), 'attended', null, 'x')) = 'EVENT_NOT_ENDED'
    and pg_temp.err(public.api_admin_attendance(pg_temp.ev('past'), pg_temp.u('ann'), 'maybe', null, 'x')) = 'VALIDATION'
    and pg_temp.err(public.api_admin_attendance(pg_temp.ev('past'), pg_temp.u('cat'), 'attended', null, 'x')) = 'NOT_FOUND',
  'attendance is corrected only for accepted members of ended events');
select pg_temp.check(public.api_admin_attendance(pg_temp.ev('past'), pg_temp.u('ann'), 'no_show', null, 'host dispute')->'data'->>'attendance' = 'no_show'
    and pg_temp.actions('attendance_no_show') = 1, 'a moderator corrects attendance after the window');
select pg_temp.check(public.api_admin_actions(pg_temp.ev('past'))->'data'->0->>'reason' = 'host dispute — Ann Person'
    and public.api_admin_actions(pg_temp.ev('past'))->'data'->0->>'target_label' = 'Football past',
  'the log names the member and the event');
select pg_temp.check(public.api_admin_event(pg_temp.ev('past'))->'data'->'members'->1->>'attendance' = 'no_show'
    and public.api_admin_event(pg_temp.ev('past'))->'data' ? 'messages' is false,
  'the event view lists members with attendance and no chat');

-- Suspension: leaves upcoming events, cancels the ones they host, blocks everything.
select pg_temp.check(pg_temp.err(public.api_admin_user_suspend(pg_temp.u('mod'), null, 'x')) = 'STAFF_ACCOUNT',
  'staff accounts are not suspended here');
create temp table s as select public.api_admin_user_suspend(pg_temp.u('ann'), pg_temp.id('user_report'), 'harassment')->'data' d;
select pg_temp.check((select d->>'account_state' from s) = 'suspended'
    and (select d->>'removed_from_events' from s) = '1' and (select d->>'cancelled_events' from s) = '1',
  'suspending reports what it changed');
select pg_temp.check(pg_temp.status('ann', 'game') = 'removed' and pg_temp.status('ann', 'past') = 'accepted',
  'the member leaves upcoming events only');
select pg_temp.check((pg_temp.event_row('anns')).status = 'cancelled'
    and (pg_temp.event_row('anns')).cancel_reason = 'Cancelled by SportHop moderators'
    and pg_temp.status('cat', 'anns') = 'expired',
  'their upcoming event is cancelled without the moderator''s note');
select pg_temp.check(pg_temp.notified('bob', 'anns', 'event_cancelled'), 'its participants are notified');
select pg_temp.check(pg_temp.report_state(pg_temp.id('user_report')) = 'in_review', 'acting on a case puts it in review');
select pg_temp.check(public.api_admin_user_suspend(pg_temp.u('ann'), null, 'again')->'data'->>'account_state' = 'suspended'
    and pg_temp.actions('user_suspend') = 1, 'suspending again changes nothing');
select pg_temp.as_('ann');
select pg_temp.check(pg_temp.err(public.api_event_request(pg_temp.ev('game'), null)) is not null
    and pg_temp.err(public.api_report_create('user', pg_temp.u('bob'), 'spam', null)) = 'ACCOUNT_NOT_ACTIVE',
  'a suspended member cannot act');
select pg_temp.as_('bob');
select pg_temp.check(pg_temp.err(public.api_profile(pg_temp.u('ann'))) = 'NOT_FOUND', 'their profile is hidden');
select pg_temp.as_mod();
select pg_temp.check(public.api_admin_users(null)->'data' @> jsonb_build_array(jsonb_build_object('id', pg_temp.u('ann')))
    and jsonb_array_length(public.api_admin_users('bob p')->'data') = 1
    and public.api_admin_users(pg_temp.u('bob')::text)->'data'->0->>'display_name' = 'Bob Person'
    and public.api_admin_users('%')->'data' = public.api_admin_users('')->'data',
  'members are found by name or ID; the empty search lists suspended accounts');
select pg_temp.check(jsonb_array_length(public.api_admin_user(pg_temp.u('ann'))->'data'->'reports') = 1
    and public.api_admin_user(pg_temp.u('ann'))->'data'->'actions'->0->>'action' = 'user_suspend'
    and public.api_admin_user(pg_temp.u('ann'))->'data' ? 'date_of_birth' is false,
  'the member view has reports and actions, never the birth date');
select pg_temp.check(public.api_admin_user_reactivate(pg_temp.u('ann'), null, 'appeal accepted')->'data'->>'account_state' = 'active'
    and pg_temp.status('ann', 'game') = 'removed', 'reactivation restores the account, not past events');

-- Moderator cancel and photo access.
select pg_temp.check(public.api_admin_event_cancel(pg_temp.ev('game'), null, 'unsafe venue')->'data'->>'status' = 'cancelled'
    and pg_temp.notified('bob', 'game', 'event_cancelled')
    and pg_temp.err(public.api_admin_event_cancel(pg_temp.ev('past'), null, 'x')) = 'EVENT_ENDED',
  'moderators cancel events that have not ended');
reset role;
insert into x select 'photo', id from profile_photos where owner_id = pg_temp.u('ann');
update profile_photos set review_status = 'pending' where id = pg_temp.id('photo');
select pg_temp.as_mod();
select pg_temp.check(public.api_admin_photo_access(pg_temp.id('photo'))->'storage'->>'key' = 'ann/1',
  'moderators open photos whatever their review status');
select pg_temp.check(public.api_admin_photos(null)->'data' @> jsonb_build_array(jsonb_build_object('id', pg_temp.id('photo')))
    and (public.api_admin_me()->'data'->>'pending_photos')::int >= 1
    and pg_temp.err(public.api_admin_photos('junk')) = 'VALIDATION', 'photos in review are queued');
select pg_temp.check(pg_temp.err(public.api_admin_photo_review(pg_temp.id('photo'), 'reject', null, ' ')) = 'VALIDATION'
    and pg_temp.err(public.api_admin_photo_review(pg_temp.id('photo'), 'delete', null, 'x')) = 'NOT_FOUND',
  'rejecting needs a reason');
select pg_temp.check(public.api_admin_photo_review(pg_temp.id('photo'), 'reject', null, 'not a person')->'data'->>'review_status' = 'rejected'
    and public.api_admin_photo_review(pg_temp.id('photo'), 'reject', null, 'again')->'data'->>'review_status' = 'rejected'
    and pg_temp.actions('photo_reject') = 1, 'a photo is rejected once');
select pg_temp.as_('ann');
select pg_temp.check(public.api_me()->'data'->'participation'->>'ready' = 'true'
    and public.api_me()->'data'->'photos'->0->>'rejection_reason' = 'guidelines', 'the owner sees the reason; joining is not blocked');
select pg_temp.as_('bob');
select pg_temp.check(pg_temp.err(public.api_photo_access(pg_temp.id('photo'))) = 'NOT_FOUND', 'others do not see it');
select pg_temp.as_mod();
select pg_temp.check(public.api_admin_photo_review(pg_temp.id('photo'), 'approve', null, null)->'data'->>'review_status' = 'approved'
    and pg_temp.actions('photo_approve') = 1, 'approving needs no reason');
select pg_temp.as_('bob');
select pg_temp.check(public.api_photo_access(pg_temp.id('photo'))->'storage'->>'key' = 'ann/1', 'an approved photo is shown');
select pg_temp.as_mod();
select pg_temp.check((select count(*) from jsonb_array_elements(public.api_admin_actions(null)->'data') a
      where a->'moderator'->>'id' = pg_temp.u('mod')::text) = pg_temp.actions('message_remove')
    + pg_temp.actions('report_note') + pg_temp.actions('report_close') + pg_temp.actions('report_reopen')
    + pg_temp.actions('event_hide') + pg_temp.actions('event_unhide') + pg_temp.actions('attendance_no_show')
    + pg_temp.actions('user_suspend') + pg_temp.actions('user_reactivate') + pg_temp.actions('event_cancel')
    + pg_temp.actions('photo_reject') + pg_temp.actions('photo_approve')
    and pg_temp.actions('event_cancel') = 1,
  'the decision log has every action');
reset role;

rollback;
