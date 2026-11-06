-- Reverts 20261106120300_outbox_worker.sql. Run this one first and unschedule the worker before it.
begin;
drop function public.outbox_fail(uuid, integer, text);
drop function public.outbox_complete(uuid, integer);
drop function public.outbox_claim(integer, integer);
drop function public.outbox_max_attempts();
drop function public.outbox_enqueue(text, text, jsonb, timestamptz);
drop index public.outbox_locked;
drop index public.outbox_due;
create index outbox_due on public.outbox (due_at) where state in ('pending', 'failed');
alter table public.outbox drop column locked_until;
commit;
