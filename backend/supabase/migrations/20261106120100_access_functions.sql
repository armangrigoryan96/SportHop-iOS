-- SC-01 safe projections. Every read of event data goes through these functions: public payloads
-- exclude private tables, and each function checks the actor from the session itself. Forbidden
-- private resources answer 404 so their existence stays hidden.

create function public.actor_is_active(uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select account_state = 'active' from public.account_private where user_id = uid), false)
$$;

create function public.actor_is_moderator(uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.actor_is_active(uid) and exists (select 1 from public.staff_roles where user_id = uid)
$$;

-- Host and accepted members only. Access ends immediately on removal or leaving, and 30 days
-- after the event ended or was cancelled. Drafts belong to the host.
create function public.actor_can_read_event_private(p_event_id uuid, uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.actor_is_active(uid) and (
    exists (
      select 1
      from public.event_memberships m
      join public.events e on e.id = m.event_id
      where m.event_id = p_event_id and m.user_id = uid and m.status = 'accepted'
        and e.status <> 'draft'
        and now() <= coalesce(e.cancelled_at, e.end_at) + interval '30 days')
    or exists (
      select 1 from public.events e
      where e.id = p_event_id and e.host_id = uid and e.status = 'draft'))
$$;

-- Guest-safe event details: first name of the host and an anonymous participant count.
create function public.api_event_summary(p_event_id uuid)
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
  select * into e from public.events where id = p_event_id;
  if e.id is null or not (
    (e.status = 'published' and e.moderation_visibility = 'visible' and e.end_at > now())
    or public.actor_can_read_event_private(e.id, uid)) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  return jsonb_build_object('data', jsonb_build_object(
    'id', e.id, 'title', e.title, 'description', e.description, 'sport_id', e.sport_id,
    'city_id', e.city_id, 'venue_name', e.venue_name, 'venue_address', e.venue_address,
    'location', case when e.location is null then null else jsonb_build_object(
      'lat', extensions.st_y(e.location::extensions.geometry),
      'lng', extensions.st_x(e.location::extensions.geometry)) end,
    'start_at', e.start_at, 'end_at', e.end_at, 'timezone', e.timezone, 'capacity', e.capacity,
    'beginner_friendly', e.beginner_friendly, 'event_languages', to_jsonb(e.event_languages),
    'equipment_notes', e.equipment_notes, 'price_minor', e.price_minor, 'currency', e.currency,
    'payment_mode', e.payment_mode, 'booking_status', e.booking_status,
    'cancellation_note', e.cancellation_note, 'waitlist_enabled', e.waitlist_enabled,
    'status', e.status, 'version', e.version,
    'host_first_name', (select split_part(p.display_name, ' ', 1) from public.profiles p where p.id = e.host_id),
    'participant_count', (select count(*) from public.event_memberships m
      where m.event_id = e.id and m.status = 'accepted')));
end;
$$;

create function public.api_event_private(p_event_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  ep public.event_private;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Session missing or expired');
  end if;
  if not public.actor_can_read_event_private(p_event_id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  select * into ep from public.event_private where event_id = p_event_id;
  return jsonb_build_object('data', jsonb_build_object(
    'event_id', p_event_id, 'payment_instructions', coalesce(ep.payment_instructions, ''),
    'external_group_type', ep.external_group_type, 'external_group_url', ep.external_group_url));
end;
$$;

-- Accepted roster for signed-in active adults. Blocked members are hidden from the blocker.
create function public.api_event_roster(p_event_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  visible boolean;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Session missing or expired');
  end if;
  select (e.status = 'published' and e.moderation_visibility = 'visible' and e.end_at > now())
    or public.actor_can_read_event_private(e.id, uid)
  into visible
  from public.events e where e.id = p_event_id;
  if not coalesce(visible, false) or not public.actor_is_active(uid) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'display_name', p.display_name, 'role', m.role)
      order by m.role, p.display_name, m.user_id)
    from public.event_memberships m
    join public.profiles p on p.id = m.user_id
    where m.event_id = p_event_id and m.status = 'accepted'
      and not exists (select 1 from public.blocks b where b.blocker_id = uid and b.blocked_id = m.user_id)),
    '[]'::jsonb));
end;
$$;

-- Event chat history, oldest first. Removed messages are tombstones; authors the actor blocked
-- are filtered out.
create function public.api_event_messages(p_event_id uuid, p_after bigint default 0, p_limit integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  page_size integer := least(greatest(coalesce(p_limit, 30), 1), 100);
  items jsonb;
  last_sequence bigint;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Session missing or expired');
  end if;
  if not public.actor_can_read_event_private(p_event_id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  select jsonb_agg(jsonb_build_object(
      'id', page.id, 'sequence', page.sequence, 'author_id', page.author_id, 'kind', page.kind,
      'body', page.body, 'removed', page.removed_at is not null, 'created_at', page.created_at)
      order by page.sequence),
    max(page.sequence)
  into items, last_sequence
  from (
    select m.* from public.messages m
    where m.event_id = p_event_id and m.sequence > coalesce(p_after, 0)
      and not exists (select 1 from public.blocks b where b.blocker_id = uid and b.blocked_id = m.author_id)
    order by m.sequence
    limit page_size) page;
  return jsonb_strip_nulls(jsonb_build_object(
    'data', coalesce(items, '[]'::jsonb),
    'next_cursor', case when jsonb_array_length(coalesce(items, '[]'::jsonb)) = page_size then last_sequence end));
end;
$$;

-- Case access for moderators: reports only, and every read is audited.
create function public.api_mod_read_report(p_report_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  r public.reports;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Session missing or expired');
  end if;
  select * into r from public.reports where id = p_report_id;
  if r.id is null or not public.actor_is_moderator(uid) then
    return public.api_error(404, 'NOT_FOUND', 'Report not found');
  end if;
  insert into public.audit_logs (actor_id, action, target_type, target_id)
  values (uid, 'report.read', 'report', r.id);
  return jsonb_build_object('data', jsonb_build_object(
    'id', r.id, 'target_type', r.target_type, 'target_id', r.target_id, 'reason', r.reason,
    'explanation', r.explanation, 'evidence_ref', r.evidence_ref, 'state', r.state,
    'created_at', r.created_at));
end;
$$;

revoke execute on function public.actor_is_active(uuid), public.actor_is_moderator(uuid),
  public.actor_can_read_event_private(uuid, uuid), public.api_event_summary(uuid),
  public.api_event_private(uuid), public.api_event_roster(uuid),
  public.api_event_messages(uuid, bigint, integer), public.api_mod_read_report(uuid)
  from public, anon, authenticated;
grant execute on function public.api_event_summary(uuid) to anon, authenticated;
grant execute on function public.api_event_private(uuid), public.api_event_roster(uuid),
  public.api_event_messages(uuid, bigint, integer), public.api_mod_read_report(uuid)
  to authenticated;
