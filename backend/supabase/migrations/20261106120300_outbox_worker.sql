-- SC-01 outbox worker support. Rows move pending -> processing -> sent. A failed attempt returns to
-- pending with a backoff; after the last attempt the row stays in `failed` for a person to review.
-- Delivery is at-least-once, so handlers use dedupe_key to stay idempotent.

alter table public.outbox add column locked_until timestamptz;
drop index public.outbox_due;
create index outbox_due on public.outbox (due_at) where state = 'pending';
create index outbox_locked on public.outbox (locked_until) where state = 'processing';

-- Called inside the transaction of the command that caused it (later tickets), so the outbox row
-- commits or rolls back together with the change. A repeated key returns null and adds nothing.
create function public.outbox_enqueue(p_dedupe_key text, p_kind text, p_payload jsonb default '{}', p_due_at timestamptz default now())
returns uuid
language sql
security definer
set search_path = ''
as $$
  insert into public.outbox (dedupe_key, kind, payload, due_at)
  values (p_dedupe_key, p_kind, p_payload, p_due_at)
  on conflict (dedupe_key) do nothing
  returning id
$$;

-- SKIP LOCKED lets several workers run without taking the same row. A row whose worker died is
-- picked up again once its lock expires, unless it has used all its attempts.
create function public.outbox_claim(p_limit integer default 20, p_lock_seconds integer default 120)
returns table (id uuid, dedupe_key text, kind text, payload jsonb, attempts integer)
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.outbox o
  set state = 'failed', locked_until = null, last_error = coalesce(o.last_error, 'worker stopped responding')
  where o.state = 'processing' and o.locked_until < now() and o.attempts >= public.outbox_max_attempts();

  return query
  with due as (
    select o.id
    from public.outbox o
    where (o.state = 'pending' and o.due_at <= now())
      or (o.state = 'processing' and o.locked_until < now())
    order by o.due_at, o.id
    limit least(greatest(coalesce(p_limit, 20), 1), 100)
    for update skip locked)
  update public.outbox o
  set state = 'processing', attempts = o.attempts + 1,
    locked_until = now() + make_interval(secs => p_lock_seconds)
  from due
  where o.id = due.id
  returning o.id, o.dedupe_key, o.kind, o.payload, o.attempts;
end;
$$;

create function public.outbox_max_attempts()
returns integer
language sql
immutable
set search_path = ''
as $$
  select 8
$$;

-- p_attempt guards against a slow worker reporting on a row that another worker has since claimed.
create function public.outbox_complete(p_id uuid, p_attempt integer)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.outbox
  set state = 'sent', locked_until = null, last_error = null
  where id = p_id and state = 'processing' and attempts = p_attempt;
  return found;
end;
$$;

-- Backoff doubles from 1 minute up to 1 hour.
create function public.outbox_fail(p_id uuid, p_attempt integer, p_error text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.outbox
  set state = (case when attempts >= public.outbox_max_attempts() then 'failed' else 'pending' end)::public.outbox_state,
    due_at = now() + least(make_interval(mins => power(2, least(attempts - 1, 10))::integer), interval '1 hour'),
    locked_until = null,
    last_error = left(coalesce(p_error, 'unknown error'), 1000)
  where id = p_id and state = 'processing' and attempts = p_attempt;
  return found;
end;
$$;

revoke execute on function public.outbox_enqueue(text, text, jsonb, timestamptz),
  public.outbox_claim(integer, integer), public.outbox_max_attempts(),
  public.outbox_complete(uuid, integer), public.outbox_fail(uuid, integer, text)
  from public, anon, authenticated;
grant execute on function public.outbox_claim(integer, integer), public.outbox_complete(uuid, integer),
  public.outbox_fail(uuid, integer, text)
  to service_role;
