-- Reverts 20261204120000_event_scores.sql: no scores; event detail and profile games as before
-- (bodies from 20261127120000_court_view.sql and 20261202120000_profile_games.sql).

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
  can_private boolean := false;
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
    can_private := true;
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
          'photo_id', public.member_avatar(m.user_id), 'role', m.role,
          'level', (select ps.skill_level from public.profile_sports ps
            where ps.user_id = m.user_id and ps.sport_id = e.sport_id))
          || case when is_host and m.role = 'participant' then jsonb_build_object('attendance', m.attendance)
             else '{}' end
          order by m.role, m.created_at)
        from public.event_memberships m
        join public.profiles p on p.id = m.user_id
        where m.event_id = e.id and m.status = 'accepted' and not public.blocked_between(uid, m.user_id)),
      '[]') end,
    'private', case when can_private then jsonb_build_object(
        'payment_instructions', coalesce(ep.payment_instructions, ''),
        'external_group_type', ep.external_group_type, 'external_group_url', ep.external_group_url) end,
    'viewer', jsonb_build_object(
      'action', public.event_viewer_action(e, uid, accepted),
      'membership_status', case when ms.id is not null then public.membership_effective_status(ms, e) end,
      'payment_status', pr.status,
      'request_count', case when is_host then public.event_open_request_count(e) end,
      'attendance_open', case when is_host then public.attendance_open(e) end,
      'attendance', case when member and ms.role = 'participant' and ms.status = 'accepted'
        and ms.attendance <> 'unknown' then ms.attendance end,
      'feedback', case when member then public.feedback_state(e, ms) end,
      'blocked_member_present', case when member then exists (
        select 1 from public.event_memberships m
        where m.event_id = e.id and m.status = 'accepted' and m.user_id <> uid
          and public.blocked_between(uid, m.user_id)) end)));
end;
$$;

create or replace function public.api_profile_games(p_profile_id uuid, p_when text, p_cursor text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  p public.profiles;
  upcoming boolean := p_when = 'upcoming';
  page_size integer := case when p_when = 'upcoming' then 20 else 10 end;
  cursor_start timestamptz;
  cursor_id uuid;
  rows_json jsonb;
  match_count integer;
  last_start timestamptz;
  last_id uuid;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'PROFILE_INCOMPLETE', 'Finish your profile to view members');
  end if;
  if p_when is null or p_when not in ('upcoming', 'past') then
    return public.api_error(400, 'VALIDATION', 'Unknown when', '{"when": "invalid"}');
  end if;
  select * into p from public.profiles where id = p_profile_id;
  if p.id is null or p.onboarding_state <> 'complete' or not public.actor_is_active(p.id)
    or public.blocked_between(uid, p.id) then
    return public.api_error(404, 'NOT_FOUND', 'Profile not found');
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
    select e, m.role from public.event_memberships m
    join public.events e on e.id = m.event_id
    where m.user_id = p.id and m.status = 'accepted'
      and e.status in ('published', 'completed') and e.moderation_visibility = 'visible'
      and not public.blocked_between(uid, e.host_id)
      and case when upcoming then e.status = 'published' and e.end_at > now() else e.end_at <= now() end
      and (cursor_id is null
        or (upcoming and (e.start_at, e.id) > (cursor_start, cursor_id))
        or (not upcoming and (e.start_at, e.id) < (cursor_start, cursor_id)))
    order by case when upcoming then e.start_at end, case when upcoming then e.id end, e.start_at desc, e.id desc
    limit page_size + 1
  ), numbered as (
    select picked.*, row_number() over (
      order by case when upcoming then (picked.e).start_at end, case when upcoming then (picked.e).id end,
        (picked.e).start_at desc, (picked.e).id desc) n
    from picked
  )
  select jsonb_agg(public.event_public_json(numbered.e, public.event_accepted_count((numbered.e).id))
      || jsonb_build_object('role', numbered.role) order by n) filter (where n <= page_size),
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

drop function public.api_event_score_delete(uuid);
drop function public.api_event_score_set(uuid, jsonb, jsonb, jsonb);
drop function public.event_score_json(public.events, boolean);
drop function public.score_winner(text, jsonb);
drop function public.sport_scored_by_sets(text);
drop table public.event_scores;
