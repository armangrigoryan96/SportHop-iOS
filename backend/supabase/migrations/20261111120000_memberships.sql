-- SC-06 join requests, waitlist, roster and private payment tracking. Every command locks the event
-- row first, so admissions, leaves, edits and cancellation queue behind each other: capacity is
-- rechecked under the lock and concurrent approvals cannot overbook. Counts are always computed
-- from memberships, so a repeated command can never double-count.

alter table public.event_memberships
  add column requested_at timestamptz not null default now(),
  -- Host-only note on a removal; never shown to other members.
  add column removal_reason text check (char_length(removal_reason) between 1 and 200);
create index event_memberships_user_requested on public.event_memberships (user_id, requested_at);

create function public.ms_epoch(ts timestamptz)
returns text
language sql
immutable
set search_path = ''
as $$
  select (extract(epoch from ts) * 1000)::bigint::text
$$;

create function public.member_ready(uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((public.me_json(uid)->'participation'->>'ready')::boolean, false)
$$;

-- Requests expire at the start time. Until the worker has marked them, readers see them as expired.
create function public.membership_effective_status(m public.event_memberships, e public.events)
returns public.membership_status
language sql
stable
set search_path = ''
as $$
  select case when m.status in ('pending', 'waitlisted') and e.start_at <= now()
    then 'expired'::public.membership_status else m.status end
$$;

create function public.membership_json(m public.event_memberships, e public.events)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'event_id', m.event_id, 'user_id', m.user_id, 'role', m.role,
    'status', public.membership_effective_status(m, e), 'request_note', m.request_note,
    'requested_at', m.requested_at, 'decided_at', m.decided_at,
    'participant_count', public.event_accepted_count(e.id), 'capacity', e.capacity)
$$;

-- A member keeps seeing their own payment status after leaving or being removed, until 30 days
-- after the event ended or was cancelled. Declined and expired requests never had a record.
create function public.payment_visible_to_self(p_event_id uuid, uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.payment_records r
    join public.event_memberships m on m.event_id = r.event_id and m.user_id = r.participant_id
    join public.events e on e.id = r.event_id
    where r.event_id = p_event_id and r.participant_id = uid
      and m.status in ('accepted', 'left', 'removed')
      and now() <= coalesce(e.cancelled_at, e.end_at) + interval '30 days')
$$;

-- When an accepted place opens and people are waiting, the host hears about it. Nobody is
-- admitted automatically.
create function public.event_place_opened(e public.events, m public.event_memberships)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if e.start_at > now() and exists (
      select 1 from public.event_memberships where event_id = e.id and status = 'waitlisted') then
    perform public.event_notify(e.id, 'waitlist_place_open',
      'waitlist_place_open:' || m.id || ':' || public.ms_epoch(m.decided_at), array[e.host_id]);
  end if;
end;
$$;

-- POST /v1/events/:id/requests {note}. Pending while a place remains, waitlisted when full and
-- the host allows a waitlist, otherwise EVENT_FULL. Repeating a request returns the current one.
create function public.api_event_request(p_event_id uuid, p_note text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  m public.event_memberships;
  note text := coalesce(btrim(p_note), '');
  accepted integer;
  new_status public.membership_status;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  if not public.member_ready(uid) then
    return public.api_error(403, 'PROFILE_INCOMPLETE', 'Complete your profile to join events');
  end if;
  select * into e from public.events where id = p_event_id for update;
  if e.id is null or e.status = 'draft' or e.moderation_visibility <> 'visible'
      or public.blocked_between(uid, e.host_id) or not public.actor_is_active(e.host_id) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  if e.host_id = uid then
    return public.api_error(409, 'IS_HOST', 'You host this event');
  end if;
  select * into m from public.event_memberships where event_id = e.id and user_id = uid;
  if m.status in ('pending', 'waitlisted', 'accepted') and (m.status = 'accepted' or e.start_at > now()) then
    return jsonb_build_object('data', public.membership_json(m, e));
  end if;
  if e.status = 'cancelled' then
    return public.api_error(409, 'EVENT_CANCELLED', 'This event was cancelled');
  end if;
  if e.status = 'completed' or e.start_at <= now() then
    return public.api_error(409, 'EVENT_STARTED', 'This event has already started');
  end if;
  if m.status in ('declined', 'removed', 'expired') then
    return public.api_error(409, 'REQUEST_NOT_ALLOWED', 'You can''t request this event');
  end if;
  if char_length(note) > 300 then
    return public.api_error(400, 'VALIDATION', 'Introduction is up to 300 characters', '{"note": "length"}');
  end if;
  if (select count(*) from public.event_memberships
      where user_id = uid and role = 'participant' and requested_at > now() - interval '1 day') >= 30 then
    return public.api_error(429, 'RATE_LIMITED', 'You can send up to 30 requests a day');
  end if;

  accepted := public.event_accepted_count(e.id);
  if accepted < e.capacity then
    new_status := 'pending';
  elsif e.waitlist_enabled then
    new_status := 'waitlisted';
  else
    return public.api_error(409, 'EVENT_FULL', 'This event is full',
      jsonb_build_object('participant_count', accepted::text, 'capacity', e.capacity::text));
  end if;

  -- A member who left may ask again before the start.
  insert into public.event_memberships (event_id, user_id, role, status, request_note, requested_at)
  values (e.id, uid, 'participant', new_status, note, now())
  on conflict (event_id, user_id) do update set
    status = excluded.status, request_note = excluded.request_note, requested_at = excluded.requested_at,
    decided_at = null, removal_reason = null
  returning * into m;
  perform public.event_notify(e.id, 'join_request',
    'join_request:' || m.id || ':' || public.ms_epoch(m.requested_at), array[e.host_id]);
  return jsonb_build_object('data', public.membership_json(m, e));
end;
$$;

-- POST /v1/events/:id/members/:user_id/decision {decision: accept|decline|remove, reason?}
-- Host only. Admission rechecks capacity, status, start time, both accounts and blocks under the
-- event lock. Repeating a decision returns the current state without a second notification.
create function public.api_event_decision(p_event_id uuid, p_user_id uuid, p_decision text, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  m public.event_memberships;
  reason text := nullif(btrim(p_reason), '');
  accepted integer;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  if p_decision is null or p_decision not in ('accept', 'decline', 'remove') then
    return public.api_error(400, 'VALIDATION', 'Unknown decision', '{"decision": "invalid"}');
  end if;
  e := public.event_for_host(p_event_id, uid);
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  select * into m from public.event_memberships
  where event_id = e.id and user_id = p_user_id and role = 'participant' for update;
  if m.id is null then return public.api_error(404, 'NOT_FOUND', 'Member not found'); end if;

  if p_decision = 'accept' then
    if m.status = 'accepted' then return jsonb_build_object('data', public.membership_json(m, e)); end if;
    if m.status not in ('pending', 'waitlisted') then
      return public.api_error(409, 'NOT_A_REQUEST', 'This request is no longer open');
    end if;
    if e.status = 'cancelled' then
      return public.api_error(409, 'EVENT_CANCELLED', 'This event was cancelled');
    end if;
    if e.status <> 'published' or e.start_at <= now() then
      return public.api_error(409, 'EVENT_STARTED', 'Requests close when the event starts');
    end if;
    if not public.actor_is_active(m.user_id) or not public.member_ready(m.user_id)
        or public.blocked_between(uid, m.user_id) then
      return public.api_error(409, 'MEMBER_UNAVAILABLE', 'This member can''t join right now');
    end if;
    accepted := public.event_accepted_count(e.id);
    if accepted >= e.capacity then
      return public.api_error(409, 'EVENT_FULL', 'No places left',
        jsonb_build_object('participant_count', accepted::text, 'capacity', e.capacity::text));
    end if;
    update public.event_memberships set status = 'accepted', decided_at = now()
    where id = m.id returning * into m;
    insert into public.chat_reads (event_id, user_id) values (e.id, m.user_id) on conflict do nothing;
    -- An earlier record (the member left and came back) is kept as it was.
    if e.payment_mode <> 'free' then
      insert into public.payment_records (event_id, participant_id)
      values (e.id, m.user_id)
      on conflict (event_id, participant_id) do nothing;
    end if;
    perform public.event_notify(e.id, 'request_accepted',
      'request_accepted:' || m.id || ':' || public.ms_epoch(m.decided_at), array[m.user_id]);

  elsif p_decision = 'decline' then
    if m.status = 'declined' then return jsonb_build_object('data', public.membership_json(m, e)); end if;
    if m.status not in ('pending', 'waitlisted') or e.start_at <= now() then
      return public.api_error(409, 'NOT_A_REQUEST', 'This request is no longer open');
    end if;
    update public.event_memberships set status = 'declined', decided_at = now()
    where id = m.id returning * into m;
    perform public.event_notify(e.id, 'request_declined', 'request_declined:' || m.id, array[m.user_id]);

  else
    if m.status = 'removed' then return jsonb_build_object('data', public.membership_json(m, e)); end if;
    if m.status <> 'accepted' then
      return public.api_error(409, 'NOT_A_MEMBER', 'Only accepted members can be removed');
    end if;
    if e.status = 'cancelled' or e.end_at <= now() then
      return public.api_error(409, 'EVENT_ENDED', 'This event is over');
    end if;
    if reason is null or char_length(reason) > 200 then
      return public.api_error(400, 'VALIDATION', 'Give a short reason (up to 200 characters)', '{"reason": "length"}');
    end if;
    update public.event_memberships set status = 'removed', decided_at = now(), removal_reason = reason
    where id = m.id returning * into m;
    insert into public.audit_logs (actor_id, action, target_type, target_id)
    values (uid, 'membership.remove', 'event_membership', m.id);
    perform public.event_notify(e.id, 'member_removed',
      'member_removed:' || m.id || ':' || public.ms_epoch(m.decided_at), array[m.user_id]);
    perform public.event_place_opened(e, m);
  end if;
  return jsonb_build_object('data', public.membership_json(m, e));
end;
$$;

-- POST /v1/events/:id/leave — withdraw a pending/waitlisted request or give up an accepted place.
-- Payment records stay as they were: settlement and refunds are between the member and the host.
create function public.api_event_leave(p_event_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  m public.event_memberships;
  was public.membership_status;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  select * into e from public.events where id = p_event_id for update;
  select * into m from public.event_memberships where event_id = e.id and user_id = uid for update;
  if e.id is null or m.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if m.role = 'host' then
    return public.api_error(409, 'IS_HOST', 'Hosts cancel the event instead of leaving');
  end if;
  if m.status = 'left' or public.membership_effective_status(m, e) not in ('pending', 'waitlisted', 'accepted') then
    return jsonb_build_object('data', public.membership_json(m, e));
  end if;
  if e.status = 'cancelled' or e.end_at <= now() then
    return public.api_error(409, 'EVENT_ENDED', 'This event is over');
  end if;
  was := m.status;
  update public.event_memberships set status = 'left', decided_at = now()
  where id = m.id returning * into m;
  if was = 'accepted' then
    perform public.event_notify(e.id, 'member_left',
      'member_left:' || m.id || ':' || public.ms_epoch(m.decided_at), array[e.host_id]);
    perform public.event_place_opened(e, m);
  end if;
  return jsonb_build_object('data', public.membership_json(m, e));
end;
$$;

-- GET /v1/events/:id/requests — host only: open requests with each member's approved profile
-- preview, pending first, then the waitlist oldest first.
create function public.api_event_requests(p_event_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  select * into e from public.events where id = p_event_id and host_id = uid;
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  return jsonb_build_object('data', jsonb_build_object(
    'capacity', e.capacity, 'participant_count', public.event_accepted_count(e.id),
    'waitlist_enabled', e.waitlist_enabled,
    'requests', coalesce((
      select jsonb_agg(jsonb_build_object(
          'user_id', m.user_id, 'status', m.status, 'request_note', m.request_note,
          'requested_at', m.requested_at, 'display_name', p.display_name,
          'photo_id', public.member_avatar(m.user_id),
          'about_preview', left(p.about, 160),
          'sports', coalesce((select jsonb_agg(sport_id order by sport_id)
            from public.profile_sports where user_id = m.user_id), '[]'),
          'languages', coalesce((select jsonb_agg(language_code order by language_code)
            from public.profile_languages where user_id = m.user_id), '[]'))
        order by m.status = 'waitlisted', m.requested_at, m.id)
      from public.event_memberships m
      join public.profiles p on p.id = m.user_id
      where m.event_id = e.id and m.status in ('pending', 'waitlisted') and e.start_at > now()
        and e.status = 'published' and not public.blocked_between(uid, m.user_id)), '[]')));
end;
$$;

create function public.payment_json(r public.payment_records, e public.events)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'user_id', r.participant_id, 'status', r.status, 'updated_at', r.updated_at,
    'updated_by', case when r.updated_by = e.host_id then 'host'
      when r.updated_by = r.participant_id then 'participant' end)
$$;

-- GET /v1/events/:id/payments — the host gets every record with the member's state; a participant
-- gets only their own. Free events have no records.
create function public.api_event_payments(p_event_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  r public.payment_records;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  select * into e from public.events where id = p_event_id;
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if e.host_id = uid then
    return jsonb_build_object('data', coalesce((
      select jsonb_agg(public.payment_json(r2, e) || jsonb_build_object(
          'display_name', p.display_name, 'photo_id', public.member_avatar(r2.participant_id),
          'membership_status', m.status)
        order by m.status <> 'accepted', p.display_name, r2.participant_id)
      from public.payment_records r2
      join public.event_memberships m on m.event_id = r2.event_id and m.user_id = r2.participant_id
      join public.profiles p on p.id = r2.participant_id
      where r2.event_id = e.id), '[]'));
  end if;
  if not public.payment_visible_to_self(e.id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  select * into r from public.payment_records where event_id = e.id and participant_id = uid;
  return jsonb_build_object('data', jsonb_build_array(public.payment_json(r, e)));
end;
$$;

-- PATCH /v1/events/:id/payments/:user_id {status}. The host sets unconfirmed or host_confirmed for
-- anyone (also corrects a confirmation back). A participant may only report their own payment,
-- from unconfirmed, while accepted, and cannot overwrite the host's confirmation. Every change
-- records actor and time, is audited and notifies the other side. Not bank verification.
create function public.api_event_payment_update(p_event_id uuid, p_user_id uuid, p_status text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  r public.payment_records;
  m public.event_memberships;
  is_host boolean;
  new_status public.payment_status;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  select * into e from public.events where id = p_event_id for update;
  is_host := e.host_id = uid;
  if e.id is null or not (is_host or p_user_id = uid) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  select * into r from public.payment_records where event_id = e.id and participant_id = p_user_id for update;
  select * into m from public.event_memberships where event_id = e.id and user_id = p_user_id;
  if r.id is null or (not is_host and not public.payment_visible_to_self(e.id, uid)) then
    return public.api_error(404, 'NOT_FOUND', 'Payment record not found');
  end if;
  if p_status is null or not (p_status = any (enum_range(null::public.payment_status)::text[]))
      or (is_host and p_status = 'participant_reported') or (not is_host and p_status <> 'participant_reported') then
    return public.api_error(400, 'VALIDATION', 'Status not allowed', '{"status": "invalid"}');
  end if;
  new_status := p_status::public.payment_status;
  if r.status = new_status then
    return jsonb_build_object('data', public.payment_json(r, e));
  end if;
  if not is_host then
    if r.status = 'host_confirmed' then
      return public.api_error(409, 'PAYMENT_CONFIRMED', 'The organizer has already confirmed your payment');
    end if;
    if m.status <> 'accepted' then
      return public.api_error(409, 'NOT_A_MEMBER', 'Only accepted members can report a payment');
    end if;
  end if;

  update public.payment_records set status = new_status, updated_by = uid, updated_at = now()
  where id = r.id returning * into r;
  insert into public.audit_logs (actor_id, action, target_type, target_id)
  values (uid, 'payment.' || new_status, 'payment_record', r.id);
  perform public.event_notify(e.id, case when is_host then 'payment_updated' else 'payment_reported' end,
    'payment:' || r.id || ':' || new_status || ':' || public.ms_epoch(r.updated_at),
    array[case when is_host then r.participant_id else e.host_id end]);
  return jsonb_build_object('data', public.payment_json(r, e));
end;
$$;

-- Marks requests of started events expired and tells each person once. The worker runs it; until
-- then readers already treat those requests as expired.
create function public.expire_started_requests()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  m record;
  n integer := 0;
begin
  for m in
    update public.event_memberships ms set status = 'expired', decided_at = now()
    from public.events e
    where e.id = ms.event_id and ms.status in ('pending', 'waitlisted') and e.start_at <= now()
    returning ms.id, ms.event_id, ms.user_id
  loop
    perform public.event_notify(m.event_id, 'request_expired', 'request_expired:' || m.id, array[m.user_id]);
    n := n + 1;
  end loop;
  return n;
end;
$$;

-- What the viewer can do. Open requests stop at the start time.
create or replace function public.event_viewer_action(e public.events, uid uuid, accepted integer)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  st public.membership_status;
  is_host boolean := uid is not null and e.host_id = uid;
begin
  if uid is not null then
    select status into st from public.event_memberships where event_id = e.id and user_id = uid;
  end if;
  return case
    when e.status = 'cancelled' then 'cancelled'
    when e.status = 'completed' or e.end_at <= now() then 'ended'
    when is_host then 'manage'
    when st = 'accepted' then 'open_chat'
    when e.start_at <= now() then 'started'
    when st = 'pending' then 'pending'
    when st = 'waitlisted' then 'waitlisted'
    when uid is null then 'sign_in'
    when not public.member_ready(uid) then 'complete_profile'
    when st in ('declined', 'removed', 'expired') then 'unavailable'
    when accepted >= e.capacity and e.waitlist_enabled then 'join_waitlist'
    when accepted >= e.capacity then 'full'
    else 'request'
  end;
end;
$$;

-- Details now also carry the private block (host and accepted members only), the viewer's own
-- payment status and, for the host, the number of open requests.
create or replace function public.api_event_detail(p_event_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  member boolean := uid is not null and public.actor_is_active(uid);
  e public.events;
  host public.profiles;
  ms public.event_memberships;
  ep public.event_private;
  pr public.payment_records;
  accepted integer;
begin
  select * into e from public.events where id = p_event_id;
  if e.id is null
    or (e.status = 'draft' and e.host_id is distinct from uid)
    or (e.moderation_visibility <> 'visible' and e.host_id is distinct from uid)
    or public.blocked_between(uid, e.host_id) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  select * into host from public.profiles where id = e.host_id;
  accepted := public.event_accepted_count(e.id);
  if uid is not null then
    select * into ms from public.event_memberships where event_id = e.id and user_id = uid;
  end if;
  if e.status <> 'draft' and public.actor_can_read_event_private(e.id, uid) then
    select * into ep from public.event_private where event_id = e.id;
  end if;
  if member and public.payment_visible_to_self(e.id, uid) then
    select * into pr from public.payment_records where event_id = e.id and participant_id = uid;
  end if;

  return jsonb_build_object('data', public.event_public_json(e, accepted) || jsonb_build_object(
    'description', e.description, 'equipment_notes', e.equipment_notes,
    'cancellation_note', e.cancellation_note, 'cancelled_at', e.cancelled_at,
    'cancel_reason', e.cancel_reason, 'version', e.version,
    -- Guests see the host's first name only.
    'host', case when member then jsonb_build_object(
        'id', host.id, 'display_name', host.display_name, 'photo_id', public.member_avatar(host.id))
      else jsonb_build_object('first_name', split_part(host.display_name, ' ', 1)) end,
    'roster', case when member then coalesce((
        select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'display_name', p.display_name,
          'photo_id', public.member_avatar(m.user_id), 'role', m.role) order by m.role, m.created_at)
        from public.event_memberships m
        join public.profiles p on p.id = m.user_id
        where m.event_id = e.id and m.status = 'accepted' and not public.blocked_between(uid, m.user_id)),
      '[]') end,
    'private', case when ep.event_id is not null then jsonb_build_object(
        'payment_instructions', ep.payment_instructions,
        'external_group_type', ep.external_group_type, 'external_group_url', ep.external_group_url) end,
    'viewer', jsonb_build_object(
      'action', public.event_viewer_action(e, uid, accepted),
      'membership_status', case when ms.id is not null then public.membership_effective_status(ms, e) end,
      'payment_status', pr.status,
      'request_count', case when e.host_id = uid then (
        select count(*) from public.event_memberships
        where event_id = e.id and status in ('pending', 'waitlisted') and e.start_at > now()) end)));
end;
$$;

revoke execute on function public.ms_epoch(timestamptz), public.member_ready(uuid),
  public.membership_effective_status(public.event_memberships, public.events),
  public.membership_json(public.event_memberships, public.events),
  public.payment_visible_to_self(uuid, uuid), public.event_place_opened(public.events, public.event_memberships),
  public.api_event_request(uuid, text), public.api_event_decision(uuid, uuid, text, text),
  public.api_event_leave(uuid), public.api_event_requests(uuid),
  public.payment_json(public.payment_records, public.events), public.api_event_payments(uuid),
  public.api_event_payment_update(uuid, uuid, text), public.expire_started_requests()
  from public, anon, authenticated;
grant execute on function public.api_event_request(uuid, text), public.api_event_decision(uuid, uuid, text, text),
  public.api_event_leave(uuid), public.api_event_requests(uuid), public.api_event_payments(uuid),
  public.api_event_payment_update(uuid, uuid, text)
  to authenticated;
grant execute on function public.expire_started_requests() to service_role;
