-- SC-07 My events (Upcoming / Hosting / Past), host-entered attendance, the private "play again?"
-- question and duplicating an event into a new draft. Events still end by their end time alone;
-- the worker persists `completed` later, so every check here reads the timestamps.

-- One private answer per accepted member. Product feedback only: never shown per person.
create table public.event_feedback (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  answer text not null check (answer in ('yes', 'no', 'skip')),
  created_at timestamptz not null default now(),
  unique (event_id, user_id)
);
alter table public.event_feedback enable row level security;
revoke all on public.event_feedback from public, anon, authenticated;

create function public.event_phase(e public.events)
returns text
language sql
stable
set search_path = ''
as $$
  select case
    when e.status = 'draft' then 'draft'
    when e.status = 'cancelled' then 'cancelled'
    when e.status = 'completed' or e.end_at <= now() then 'ended'
    when e.start_at <= now() then 'in_progress'
    else 'upcoming'
  end
$$;

-- The host marks attendance from the end until seven days later.
create function public.attendance_open(e public.events)
returns boolean
language sql
stable
set search_path = ''
as $$
  select e.status in ('published', 'completed') and e.end_at <= now() and now() <= e.end_at + interval '7 days'
$$;

-- Accepted participants of an ended (not cancelled) event, until its archive closes after 30 days.
create function public.feedback_state(e public.events, m public.event_memberships)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when m.id is null or m.role <> 'participant' or m.status <> 'accepted' then null
    when e.status not in ('published', 'completed') or e.end_at > now() then null
    when exists (select 1 from public.event_feedback f where f.event_id = e.id and f.user_id = m.user_id) then 'answered'
    when now() > e.end_at + interval '30 days' then null
    else 'open'
  end
$$;

create function public.event_open_request_count(e public.events)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.event_memberships
  where event_id = e.id and status in ('pending', 'waitlisted') and e.start_at > now() and e.status = 'published'
$$;

-- One card of My events. Drafts have no membership row: the caller is their host.
create function public.my_event_card(e public.events, m public.event_memberships, uid uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select public.event_public_json(e, public.event_accepted_count(e.id)) || jsonb_build_object(
    'role', coalesce(m.role::text, 'host'),
    'membership_status', case when m.id is not null then public.membership_effective_status(m, e) end,
    'phase', public.event_phase(e),
    'cancelled_at', e.cancelled_at, 'updated_at', e.updated_at,
    'request_count', case when e.host_id = uid then public.event_open_request_count(e) end,
    'attendance_open', case when e.host_id = uid then public.attendance_open(e) end,
    -- Only the subject sees their own mark; unknown is not shown.
    'attendance', case when m.role = 'participant' and m.attendance <> 'unknown' then m.attendance end,
    'feedback', public.feedback_state(e, m))
$$;

-- Every event the caller hosts or has a membership in, with the tab it belongs to. Upcoming:
-- accepted until the end, pending/waitlisted until the start. Hosting: drafts and the host's
-- events until the end. Everything else is history.
create function public.my_event_rows(uid uuid)
returns table (ev public.events, mem public.event_memberships, bucket text)
language sql
stable
security definer
set search_path = ''
as $$
  select e, m, case
      when e.status = 'published' and ((m.status = 'accepted' and e.end_at > now())
          or (m.status in ('pending', 'waitlisted') and e.start_at > now()))
        then case when m.role = 'host' then 'hosting' else 'upcoming' end
      else 'past' end
  from public.event_memberships m
  join public.events e on e.id = m.event_id
  where m.user_id = uid and e.status <> 'draft'
    and (e.host_id = uid or (e.moderation_visibility = 'visible' and not public.blocked_between(uid, e.host_id)))
  union all
  select e, null::public.event_memberships, 'hosting'
  from public.events e
  where e.host_id = uid and e.status = 'draft'
$$;

-- GET /v1/me/events?section=upcoming|hosting|past|hosted_past&cursor=
-- Upcoming soonest first; Past and the host's own history (hosted_past) latest first, 20 a page.
-- Hosting is short (drafts are capped) and comes whole: drafts last edited first, then by start.
drop function public.api_me_events(text);
create function public.api_me_events(p_section text, p_cursor text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  page_size constant integer := 20;
  ascending boolean := p_section = 'upcoming';
  cursor_start timestamptz;
  cursor_id uuid;
  rows_json jsonb;
  match_count integer;
  last_start timestamptz;
  last_id uuid;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if p_section is null or p_section not in ('upcoming', 'hosting', 'past', 'hosted_past') then
    return public.api_error(400, 'VALIDATION', 'Unknown section', '{"section": "invalid"}');
  end if;
  if p_section = 'hosting' then
    return jsonb_build_object('data', coalesce((
      select jsonb_agg(public.my_event_card(r.ev, r.mem, uid)
        order by (r.ev).status <> 'draft', case when (r.ev).status = 'draft' then (r.ev).updated_at end desc,
          (r.ev).start_at, (r.ev).id)
      from public.my_event_rows(uid) r where r.bucket = 'hosting'), '[]'));
  end if;

  if nullif(p_cursor, '') is not null then
    begin
      cursor_start := to_timestamp(split_part(convert_from(decode(p_cursor, 'base64'), 'UTF8'), '/', 1)::numeric / 1000000);
      cursor_id := split_part(convert_from(decode(p_cursor, 'base64'), 'UTF8'), '/', 2)::uuid;
    exception when others then
      return public.api_error(400, 'VALIDATION', 'Invalid cursor', '{"cursor": "invalid"}');
    end;
  end if;

  with picked as (
    select r.ev e, r.mem m from public.my_event_rows(uid) r
    where r.bucket = case when ascending then 'upcoming' else 'past' end
      and (p_section <> 'hosted_past' or (r.ev).host_id = uid)
      and (cursor_id is null
        or (ascending and ((r.ev).start_at, (r.ev).id) > (cursor_start, cursor_id))
        or (not ascending and ((r.ev).start_at, (r.ev).id) < (cursor_start, cursor_id)))
    order by case when ascending then (r.ev).start_at end, case when ascending then (r.ev).id end,
      (r.ev).start_at desc, (r.ev).id desc
    limit page_size + 1
  ), numbered as (
    select picked.*, row_number() over (
      order by case when ascending then (picked.e).start_at end, case when ascending then (picked.e).id end,
        (picked.e).start_at desc, (picked.e).id desc) n
    from picked
  )
  select jsonb_agg(public.my_event_card(numbered.e, numbered.m, uid) order by n) filter (where n <= page_size),
    count(*),
    max((numbered.e).start_at) filter (where n = page_size),
    (array_agg((numbered.e).id) filter (where n = page_size))[1]
  into rows_json, match_count, last_start, last_id
  from numbered;

  if match_count <= page_size then
    return jsonb_build_object('data', coalesce(rows_json, '[]'));
  end if;
  return jsonb_build_object('data', rows_json, 'next_cursor', encode(convert_to(
    (extract(epoch from last_start) * 1000000)::bigint::text || '/' || last_id::text, 'UTF8'), 'base64'));
end;
$$;

-- PATCH /v1/events/:id/attendance {user_id, attendance: attended|no_show|unknown}
-- Host only, for accepted participants, from the end until seven days later. A mark changes
-- nothing else: payment records stay as they are and there is no public score.
create function public.api_event_attendance(p_event_id uuid, p_user_id uuid, p_attendance text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  m public.event_memberships;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  e := public.event_for_host(p_event_id, uid);
  if e.id is null or e.status = 'draft' then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if p_attendance is null or not (p_attendance = any (enum_range(null::public.attendance_status)::text[])) then
    return public.api_error(400, 'VALIDATION', 'Unknown attendance', '{"attendance": "invalid"}');
  end if;
  if e.status = 'cancelled' then
    return public.api_error(409, 'EVENT_CANCELLED', 'This event was cancelled');
  end if;
  if e.end_at > now() then
    return public.api_error(409, 'EVENT_NOT_ENDED', 'Mark attendance after the event ends');
  end if;
  if not public.attendance_open(e) then
    return public.api_error(409, 'ATTENDANCE_CLOSED', 'Attendance can be marked for 7 days after the event');
  end if;
  select * into m from public.event_memberships
  where event_id = e.id and user_id = p_user_id and role = 'participant' and status = 'accepted' for update;
  if m.id is null then return public.api_error(404, 'NOT_FOUND', 'Member not found'); end if;
  if m.attendance <> p_attendance::public.attendance_status then
    update public.event_memberships set attendance = p_attendance::public.attendance_status
    where id = m.id returning * into m;
    insert into public.audit_logs (actor_id, action, target_type, target_id)
    values (uid, 'attendance.' || p_attendance, 'event_membership', m.id);
  end if;
  return jsonb_build_object('data', jsonb_build_object('user_id', m.user_id, 'attendance', m.attendance));
end;
$$;

-- POST /v1/events/:id/feedback {answer: yes|no|skip} — "Would you play with this group again?"
-- Accepted participants after the end. The first answer stands; repeating returns it.
create function public.api_event_feedback(p_event_id uuid, p_answer text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  m public.event_memberships;
  state text;
  answer text;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  select * into e from public.events where id = p_event_id;
  select * into m from public.event_memberships
  where event_id = e.id and user_id = uid and role = 'participant' and status = 'accepted';
  if e.id is null or m.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if p_answer is null or p_answer not in ('yes', 'no', 'skip') then
    return public.api_error(400, 'VALIDATION', 'Answer yes, no or skip', '{"answer": "invalid"}');
  end if;
  state := public.feedback_state(e, m);
  if state is null then
    return public.api_error(409, 'FEEDBACK_CLOSED', 'This question is not open');
  end if;
  insert into public.event_feedback (event_id, user_id, answer)
  values (e.id, uid, p_answer)
  on conflict (event_id, user_id) do nothing;
  select f.answer into answer from public.event_feedback f where f.event_id = e.id and f.user_id = uid;
  return jsonb_build_object('data', jsonb_build_object('event_id', e.id, 'answer', answer));
end;
$$;

-- POST /v1/events/:id/duplicate (Idempotency-Key header) — the host's event copied into a new
-- private draft: descriptive fields and venue only. No times, no booking, no payment
-- instructions or group link, no members, messages or payment records. A retry returns the same draft.
create function public.api_event_duplicate(p_event_id uuid, p_idempotency_key uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  err jsonb := public.event_author_error(uid);
  src public.events;
  e public.events;
begin
  if err is not null then return err; end if;
  if p_idempotency_key is null then
    return public.api_error(400, 'VALIDATION', 'Idempotency-Key header required');
  end if;
  select * into src from public.events where id = p_event_id and host_id = uid;
  if src.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  perform pg_advisory_xact_lock(hashtextextended('event_create:' || uid, 0));
  select * into e from public.events where host_id = uid and create_key = p_idempotency_key;
  if e.id is not null then
    return jsonb_build_object('data', public.event_editor_json(e));
  end if;
  if (select count(*) from public.events where host_id = uid and status = 'draft') >= 20 then
    return public.api_error(429, 'TOO_MANY_DRAFTS', 'Delete or publish some drafts first');
  end if;

  insert into public.events (host_id, create_key, title, description, sport_id, city_id,
    venue_id, venue_name, venue_address, location, timezone, capacity, beginner_friendly,
    event_languages, equipment_notes, price_minor, currency, payment_mode, booking_status,
    cancellation_note, waitlist_enabled, status)
  values (uid, p_idempotency_key, src.title, src.description, src.sport_id, src.city_id,
    src.venue_id, src.venue_name, src.venue_address, src.location, src.timezone, src.capacity,
    src.beginner_friendly, src.event_languages, src.equipment_notes, src.price_minor, src.currency,
    src.payment_mode,
    case when src.booking_status = 'not_needed' then 'not_needed' else 'not_yet_reserved' end::public.booking_status,
    src.cancellation_note, src.waitlist_enabled, 'draft')
  returning * into e;
  insert into public.event_private (event_id) values (e.id);
  return jsonb_build_object('data', public.event_editor_json(e));
end;
$$;

-- Persists `completed` for events past their end. The worker runs it; readers never wait for it.
create function public.complete_ended_events()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  n integer;
begin
  update public.events set status = 'completed', updated_at = now()
  where status = 'published' and end_at <= now();
  get diagnostics n = row_count;
  return n;
end;
$$;

-- Details also carry: for the host, each roster member's attendance and whether marking is open;
-- for a participant, their own mark and the feedback question.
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
  is_host boolean;
begin
  select * into e from public.events where id = p_event_id;
  if e.id is null
    or (e.status = 'draft' and e.host_id is distinct from uid)
    or (e.moderation_visibility <> 'visible' and e.host_id is distinct from uid)
    or public.blocked_between(uid, e.host_id) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  is_host := e.host_id = uid;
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
          'photo_id', public.member_avatar(m.user_id), 'role', m.role)
          || case when is_host and m.role = 'participant' then jsonb_build_object('attendance', m.attendance)
             else '{}' end
          order by m.role, m.created_at)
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
      'request_count', case when is_host then public.event_open_request_count(e) end,
      'attendance_open', case when is_host then public.attendance_open(e) end,
      'attendance', case when member and ms.role = 'participant' and ms.status = 'accepted'
        and ms.attendance <> 'unknown' then ms.attendance end,
      'feedback', case when member then public.feedback_state(e, ms) end)));
end;
$$;

revoke execute on function public.event_phase(public.events), public.attendance_open(public.events),
  public.feedback_state(public.events, public.event_memberships), public.event_open_request_count(public.events),
  public.my_event_card(public.events, public.event_memberships, uuid), public.my_event_rows(uuid),
  public.api_me_events(text, text), public.api_event_attendance(uuid, uuid, text),
  public.api_event_feedback(uuid, text), public.api_event_duplicate(uuid, uuid), public.complete_ended_events()
  from public, anon, authenticated;
grant execute on function public.api_me_events(text, text), public.api_event_attendance(uuid, uuid, text),
  public.api_event_feedback(uuid, text), public.api_event_duplicate(uuid, uuid)
  to authenticated;
grant execute on function public.complete_ended_events() to service_role;
