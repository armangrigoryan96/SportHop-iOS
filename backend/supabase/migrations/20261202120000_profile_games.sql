-- Ticket 28: a member's profile lists their games — upcoming and past events they host or were
-- accepted to. Cancelled, draft and hidden events are left out, so are events of hosts blocked
-- either way. Cards are the Discover card plus `role` (host or participant).

-- GET /v1/profiles/:id/games?when=upcoming|past&cursor=
-- Upcoming soonest first, 20 a page; past latest first, 10 a page (the profile shows the first page
-- and "Show all" pages on).
create function public.api_profile_games(p_profile_id uuid, p_when text, p_cursor text default null)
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

revoke execute on function public.api_profile_games(uuid, text, text) from public, anon, authenticated;
grant execute on function public.api_profile_games(uuid, text, text) to authenticated;
