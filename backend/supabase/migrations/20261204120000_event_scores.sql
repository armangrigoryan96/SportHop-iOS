-- Ticket 30: the score of a game. After the end the host enters it and may correct or remove it:
-- racket sports by sets (1–5, e.g. 6-3 6-4 4-6), other sports one total (10-4). The host also says
-- who played on side A and who on side B. Members see the score with the sides on the event, guests
-- the numbers only; profile games show the score and whether that person won.
-- api_event_detail body copied from 20261127120000_court_view.sql, api_profile_games from
-- 20261202120000_profile_games.sql.

create table public.event_scores (
  event_id uuid primary key references public.events (id) on delete cascade,
  -- [[a, b], ...]: one pair per set, or a single pair for the whole game.
  sets jsonb not null,
  side_a uuid[] not null,
  side_b uuid[] not null,
  updated_at timestamptz not null default now()
);
alter table public.event_scores enable row level security;

create function public.sport_scored_by_sets(p_sport_id text)
returns boolean
language sql
immutable
set search_path = ''
as $$ select p_sport_id in ('tennis', 'padel', 'badminton', 'table_tennis') $$;

-- 'a', 'b', or null for a draw: sets won for racket sports, the total otherwise.
create function public.score_winner(p_sport_id text, p_sets jsonb)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when x.a > x.b then 'a' when x.b > x.a then 'b' end
  from (
    select
      sum(case when public.sport_scored_by_sets(p_sport_id) then ((s->>0)::int > (s->>1)::int)::int else (s->>0)::int end) a,
      sum(case when public.sport_scored_by_sets(p_sport_id) then ((s->>1)::int > (s->>0)::int)::int else (s->>1)::int end) b
    from jsonb_array_elements(p_sets) s) x
$$;

-- {sets, winner, side_a, side_b}; sides only for members (the ids match the roster).
create function public.event_score_json(e public.events, with_sides boolean)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object('sets', s.sets, 'winner', public.score_winner(e.sport_id, s.sets), 'updated_at', s.updated_at)
    || case when with_sides then jsonb_build_object('side_a', to_jsonb(s.side_a), 'side_b', to_jsonb(s.side_b)) else '{}' end
  from public.event_scores s where s.event_id = e.id
$$;

-- PUT /v1/events/:id/score {sets: [[6, 3], ...], side_a: [user ids], side_b: [user ids]}
create function public.api_event_score_set(p_event_id uuid, p_sets jsonb, p_side_a jsonb, p_side_b jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  errors jsonb := '{}';
  side_a uuid[];
  side_b uuid[];
  players uuid[];
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  e := public.event_for_host(p_event_id, uid);
  if e.id is null or e.status = 'draft' then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if e.status = 'cancelled' then return public.api_error(409, 'EVENT_CANCELLED', 'This event was cancelled'); end if;
  if e.end_at > now() then
    return public.api_error(409, 'EVENT_NOT_ENDED', 'Enter the score after the event ends');
  end if;

  if jsonb_typeof(p_sets) is distinct from 'array'
    or jsonb_array_length(p_sets) not between 1 and (case when public.sport_scored_by_sets(e.sport_id) then 5 else 1 end)
    or exists (
      select 1 from jsonb_array_elements(p_sets) s
      where jsonb_typeof(s) <> 'array' or jsonb_array_length(s) <> 2
        or exists (select 1 from jsonb_array_elements(s) n where jsonb_typeof(n) <> 'number' or n::text !~ '^\d{1,3}$')) then
    errors := errors || '{"sets": "invalid"}';
  end if;

  -- Who may be on a side: accepted participants, and the host when playing.
  select coalesce(array_agg(m.user_id), '{}') into players from public.event_memberships m
  where m.event_id = e.id and m.status = 'accepted' and (m.role <> 'host' or e.host_plays);
  begin
    if jsonb_typeof(p_side_a) = 'array' then
      select array_agg(distinct x::uuid) into side_a from jsonb_array_elements_text(p_side_a) x;
    end if;
    if jsonb_typeof(p_side_b) = 'array' then
      select array_agg(distinct x::uuid) into side_b from jsonb_array_elements_text(p_side_b) x;
    end if;
  exception when others then
    return public.api_error(400, 'VALIDATION', 'Check the highlighted fields', errors || '{"sides": "invalid"}');
  end;
  if side_a is null or side_b is null or side_a && side_b or not (side_a || side_b) <@ players then
    errors := errors || '{"sides": "invalid"}';
  end if;
  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Check the highlighted fields', errors);
  end if;

  insert into public.event_scores (event_id, sets, side_a, side_b)
  values (e.id, p_sets, side_a, side_b)
  on conflict (event_id) do update
  set sets = excluded.sets, side_a = excluded.side_a, side_b = excluded.side_b, updated_at = now();
  return jsonb_build_object('data', public.event_score_json(e, true));
end;
$$;

-- DELETE /v1/events/:id/score
create function public.api_event_score_delete(p_event_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  e := public.event_for_host(p_event_id, uid);
  if e.id is null or e.status = 'draft' then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  delete from public.event_scores where event_id = e.id;
  return jsonb_build_object('data', null);
end;
$$;

revoke execute on function public.api_event_score_set(uuid, jsonb, jsonb, jsonb) from public, anon, authenticated;
grant execute on function public.api_event_score_set(uuid, jsonb, jsonb, jsonb) to authenticated;
revoke execute on function public.api_event_score_delete(uuid) from public, anon, authenticated;
grant execute on function public.api_event_score_delete(uuid) to authenticated;
revoke execute on function public.event_score_json(public.events, boolean) from public, anon, authenticated;
revoke execute on function public.score_winner(text, jsonb) from public, anon, authenticated;
revoke execute on function public.sport_scored_by_sets(text) from public, anon, authenticated;

-- Event detail gains `score` (null until the host enters it).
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
    'score', public.event_score_json(e, member),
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

-- Profile games gain `score` {sets, winner} and `result` (won|lost|draw) for the profile's person,
-- when they were on a side.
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
      || jsonb_build_object('role', numbered.role)
      || coalesce((
        select jsonb_build_object('score', public.event_score_json(numbered.e, false),
          'result', case
            when not (p.id = any (s.side_a || s.side_b)) then null
            when public.score_winner((numbered.e).sport_id, s.sets) is null then 'draw'
            when (public.score_winner((numbered.e).sport_id, s.sets) = 'a') = (p.id = any (s.side_a)) then 'won'
            else 'lost' end)
        from public.event_scores s where s.event_id = (numbered.e).id), '{}')
      order by n) filter (where n <= page_size),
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
