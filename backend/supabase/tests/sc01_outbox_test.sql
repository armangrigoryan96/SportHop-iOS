-- SC-01 outbox: no duplicates, retries with backoff, recovery from a dead worker, clients locked
-- out. Run with scripts/test-db.sh or against a real project. Everything is rolled back.
\set ON_ERROR_STOP on
begin;

create function pg_temp.check(ok boolean, what text) returns void language plpgsql as $$
begin
  if ok is not true then raise exception 'FAILED: %', what; end if;
  raise notice 'ok - %', what;
end $$;

create function pg_temp.expect_denied(statement text, what text) returns void language plpgsql as $$
begin
  execute statement;
  raise exception 'FAILED: % (statement was allowed)', what;
exception when insufficient_privilege then
  raise notice 'ok - %', what;
end $$;

grant execute on all functions in schema pg_temp to anon, authenticated, service_role;
-- A real project has its own jobs; the claim checks below need an empty queue (rolled back at the end).
delete from public.outbox;

-- Clients ----------------------------------------------------------------------------------------
set local role anon;
select pg_temp.expect_denied('select * from public.outbox_claim()', 'guest cannot claim outbox rows');
select pg_temp.expect_denied('select public.outbox_enqueue(''k'', ''ping'')', 'guest cannot enqueue');
reset role;
set local role authenticated;
select pg_temp.expect_denied('select * from public.outbox_claim()', 'member cannot claim outbox rows');
select pg_temp.expect_denied('select public.outbox_enqueue(''k'', ''ping'')', 'member cannot enqueue');
select pg_temp.expect_denied('select public.outbox_complete(gen_random_uuid(), 1)', 'member cannot complete a row');
select pg_temp.expect_denied('select public.outbox_fail(gen_random_uuid(), 1, ''x'')', 'member cannot fail a row');
reset role;

-- Enqueue ----------------------------------------------------------------------------------------
select pg_temp.check(public.outbox_enqueue('job-1', 'ping') is not null, 'first enqueue creates a row');
select pg_temp.check(public.outbox_enqueue('job-1', 'ping') is null, 'repeated key adds nothing');
select pg_temp.check((select count(*) from public.outbox where dedupe_key = 'job-1') = 1, 'only one row exists for the key');
select public.outbox_enqueue('later', 'ping', '{}', now() + interval '1 hour');

-- Claim -------------------------------------------------------------------------------------------
set local role service_role;
create temp table claimed as select * from public.outbox_claim(10);
reset role;
select pg_temp.check((select count(*) from claimed) = 1 and (select dedupe_key from claimed) = 'job-1',
  'worker claims due rows and leaves future ones');
select pg_temp.check((select attempts from claimed) = 1, 'claim counts the attempt');
select pg_temp.check((select state from public.outbox where dedupe_key = 'job-1') = 'processing', 'claimed row is processing');
set local role service_role;
select pg_temp.check((select count(*) from public.outbox_claim(10)) = 0, 'a second worker does not get the same row');

-- Complete -----------------------------------------------------------------------------------------
select pg_temp.check(not public.outbox_complete((select id from claimed), 99), 'a stale attempt cannot complete the row');
select pg_temp.check(public.outbox_complete((select id from claimed), 1), 'worker completes the row');
reset role;
select pg_temp.check((select state from public.outbox where dedupe_key = 'job-1') = 'sent', 'row is sent');
set local role service_role;
select pg_temp.check((select count(*) from public.outbox_claim(10)) = 0, 'a sent row is never claimed again');
reset role;

-- Failure and backoff --------------------------------------------------------------------------------
select public.outbox_enqueue('flaky', 'ping');
set local role service_role;
create temp table flaky as select * from public.outbox_claim(10);
select pg_temp.check(public.outbox_fail((select id from flaky), 1, repeat('x', 2000)), 'worker records a failure');
reset role;
select pg_temp.check((select state from public.outbox where dedupe_key = 'flaky') = 'pending', 'failed attempt goes back to pending');
select pg_temp.check((select due_at from public.outbox where dedupe_key = 'flaky') = now() + interval '1 minute', 'first retry waits 1 minute');
select pg_temp.check((select char_length(last_error) from public.outbox where dedupe_key = 'flaky') = 1000, 'stored error is capped');
set local role service_role;
select pg_temp.check((select count(*) from public.outbox_claim(10)) = 0, 'row is not retried before its backoff');
reset role;

update public.outbox set attempts = 4, due_at = now() where dedupe_key = 'flaky';
set local role service_role;
select pg_temp.check((select attempts from public.outbox_claim(10)) = 5, 'last attempt is claimed');
select pg_temp.check(public.outbox_fail((select id from flaky), 5, 'still down'), 'last attempt fails');
reset role;
select pg_temp.check((select state from public.outbox where dedupe_key = 'flaky') = 'failed', 'row stops after 5 attempts (SC-09)');
select pg_temp.check((select due_at from public.outbox where dedupe_key = 'flaky') = now() + interval '16 minutes', 'backoff doubles up to the last attempt');
update public.outbox set due_at = now() - interval '1 day' where dedupe_key = 'flaky';
set local role service_role;
select pg_temp.check((select count(*) from public.outbox_claim(10)) = 0, 'a failed row is left for a person to review');
reset role;

-- Dead worker ---------------------------------------------------------------------------------------
select public.outbox_enqueue('stuck', 'ping');
update public.outbox set state = 'processing', attempts = 1, locked_until = now() - interval '1 second' where dedupe_key = 'stuck';
select public.outbox_enqueue('dead', 'ping');
update public.outbox set state = 'processing', attempts = 5, locked_until = now() - interval '1 second' where dedupe_key = 'dead';
select public.outbox_enqueue('busy', 'ping');
update public.outbox set state = 'processing', attempts = 1, locked_until = now() + interval '1 minute' where dedupe_key = 'busy';
set local role service_role;
create temp table recovered as select * from public.outbox_claim(10);
reset role;
select pg_temp.check((select count(*) from recovered) = 1 and (select dedupe_key from recovered) = 'stuck',
  'expired lock is picked up again; a live lock is left alone');
select pg_temp.check((select attempts from recovered) = 2, 'recovery counts as a new attempt');
select pg_temp.check((select state from public.outbox where dedupe_key = 'dead') = 'failed', 'a dead row without attempts left fails');
set local role service_role;
select pg_temp.check(not public.outbox_complete((select id from recovered), 1), 'the dead worker can no longer complete the row');
reset role;

rollback;
