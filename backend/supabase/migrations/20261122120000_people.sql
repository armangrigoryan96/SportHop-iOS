-- Ticket 14 People: members who opted in are listed in one city (city level only, never a place),
-- with a skill level per sport and optional "here from / until" dates. A host can invite a listed
-- member to one of their upcoming events (an inbox item and a push). Blocks hide people both ways.

alter table public.profile_sports add column skill_level text
  check (skill_level in ('beginner', 'intermediate', 'advanced'));

-- Off by default. people_listed_at orders the list (latest change first).
alter table public.profiles
  add column people_visible boolean not null default false,
  add column people_city_id text references public.cities (id),
  add column people_from date,
  add column people_until date,
  add column people_listed_at timestamptz,
  add check (people_from is null or people_until is null or people_until >= people_from),
  add check (not people_visible or people_city_id is not null);
create index profiles_people on public.profiles (people_city_id, people_listed_at desc, id) where people_visible;

-- Fixed-window counters for read endpoints that have no rows of their own to count.
create table public.rate_hits (
  user_id uuid not null references public.profiles (id) on delete cascade,
  bucket text not null check (bucket ~ '^[a-z_]{2,40}$'),
  window_start timestamptz not null,
  hits integer not null,
  primary key (user_id, bucket)
);
alter table public.rate_hits enable row level security;
revoke all on public.rate_hits from anon, authenticated;

-- Counts one hit; false once the window already has max_hits.
create function public.rate_allow(uid uuid, p_bucket text, max_hits integer, period interval)
returns boolean
language sql
security definer
set search_path = ''
as $$
  insert into public.rate_hits as r (user_id, bucket, window_start, hits)
  values (uid, p_bucket, now(), 1)
  on conflict (user_id, bucket) do update set
    window_start = case when r.window_start <= now() - period then now() else r.window_start end,
    hits = case when r.window_start <= now() - period then 1 else r.hits + 1 end
  returning hits <= max_hits
$$;

-- me_json gains profile.skill_levels and the People setting; the rest stays as it was.
alter function public.me_json(uuid) rename to me_json_base;
create function public.me_json(uid uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  me jsonb := public.me_json_base(uid);
  p public.profiles;
begin
  if me is null then return null; end if;
  select * into p from public.profiles where id = uid;
  return jsonb_set(me, '{profile,skill_levels}', public.skill_levels_json(uid))
    || jsonb_build_object('people', jsonb_build_object(
      'visible', p.people_visible,
      'city_id', p.people_city_id,
      'from', p.people_from,
      'until', p.people_until));
end;
$$;

create function public.skill_levels_json(uid uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_object_agg(sport_id, skill_level) filter (where skill_level is not null), '{}')
  from public.profile_sports where user_id = uid
$$;

-- PATCH /v1/me/profile also takes skill_levels {sport_id: level|null}. Levels apply to the sports
-- in the profile after the rest of the update; a level for another sport is ignored.
alter function public.api_me_update_profile(jsonb) rename to api_me_update_profile_base;
create function public.api_me_update_profile(payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  levels jsonb := payload -> 'skill_levels';
  result jsonb;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required');
  end if;
  if jsonb_typeof(payload) <> 'object' or not payload ? 'skill_levels' then
    return public.api_me_update_profile_base(payload);
  end if;
  if jsonb_typeof(levels) <> 'object' or exists (select 1 from jsonb_each(levels) l
      where not (l.value in ('"beginner"', '"intermediate"', '"advanced"', 'null'))
        or not exists (select 1 from public.sports s where s.id = l.key)) then
    return public.api_error(400, 'VALIDATION', 'Some fields are invalid', '{"skill_levels": "invalid"}');
  end if;
  if payload - 'skill_levels' <> '{}' then
    result := public.api_me_update_profile_base(payload - 'skill_levels');
    if result ? 'error' then return result; end if;
  end if;
  update public.profile_sports ps set skill_level = l.value #>> '{}'
  from jsonb_each(levels) l
  where ps.user_id = uid and ps.sport_id = l.key;
  return jsonb_build_object('data', public.me_json(uid));
end;
$$;

-- GET /v1/profiles/:id — same as before, plus skill_levels.
create or replace function public.api_profile(p_profile_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  p public.profiles;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required');
  end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'PROFILE_INCOMPLETE', 'Finish your profile to view members');
  end if;

  select * into p from public.profiles where id = p_profile_id;
  if p.id is null or p.onboarding_state <> 'complete' or not public.actor_is_active(p.id)
    or public.blocked_between(uid, p.id) then
    return public.api_error(404, 'NOT_FOUND', 'Profile not found');
  end if;

  return jsonb_build_object('data', jsonb_build_object(
    'id', p.id,
    'display_name', p.display_name,
    'about', p.about,
    'home_city_id', p.home_city_id,
    'neighborhood', p.neighborhood,
    'home_country', p.home_country,
    'pronouns', p.pronouns,
    'sports', coalesce((select jsonb_agg(sport_id order by sport_id)
      from public.profile_sports where user_id = p.id), '[]'),
    'skill_levels', public.skill_levels_json(p.id),
    'languages', coalesce((select jsonb_agg(language_code order by language_code)
      from public.profile_languages where user_id = p.id), '[]'),
    -- Self-reported and opt-in: hidden values stay saved but are not shown.
    'countries_played', case when p.show_countries_played then coalesce((
      select jsonb_agg(country_code order by country_code)
      from public.profile_countries_played where user_id = p.id), '[]') else '[]' end,
    -- Approved photos only; image URLs are issued separately.
    'photos', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'slot', slot) order by slot)
      from public.profile_photos where owner_id = p.id and review_status = 'approved'), '[]'),
    'is_self', p.id = uid
  ));
end;
$$;

-- PUT /v1/me/people {visible, city_id?, from?, until?}. city_id defaults to the home city and must
-- be a browsable city. Dates are local calendar days; until can't be in the past.
create function public.api_me_update_people(payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  p public.profiles;
  errors jsonb := '{}';
  k text;
  visible boolean;
  city text;
  d_from date;
  d_until date;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required');
  end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'PROFILE_INCOMPLETE', 'Finish your profile first');
  end if;
  if payload is null or jsonb_typeof(payload) <> 'object' then
    return public.api_error(400, 'VALIDATION', 'Body must be a JSON object');
  end if;
  for k in select jsonb_object_keys(payload) loop
    if not (k = any (array['visible', 'city_id', 'from', 'until'])) then
      errors := errors || jsonb_build_object(k, 'unknown_field');
    end if;
  end loop;
  select * into p from public.profiles where id = uid;

  if jsonb_typeof(payload -> 'visible') = 'boolean' then
    visible := (payload ->> 'visible')::boolean;
  else
    errors := errors || '{"visible": "required"}';
  end if;

  city := coalesce(payload ->> 'city_id', p.people_city_id, p.home_city_id);
  if jsonb_typeof(payload -> 'city_id') not in ('string', 'null') or (visible
    and not exists (select 1 from public.cities where id = city and is_active and browsing_enabled)) then
    errors := errors || '{"city_id": "invalid"}';
  end if;

  begin
    d_from := nullif(payload ->> 'from', '')::date;
  exception when others then
    errors := errors || '{"from": "invalid"}';
  end;
  begin
    d_until := nullif(payload ->> 'until', '')::date;
  exception when others then
    errors := errors || '{"until": "invalid"}';
  end;
  if d_until is not null and d_until < current_date - 1 then
    errors := errors || '{"until": "in_past"}';
  elsif d_from is not null and d_until is not null and d_until < d_from then
    errors := errors || '{"until": "before_from"}';
  end if;
  if d_from is not null and d_from > current_date + 365 then
    errors := errors || '{"from": "too_far"}';
  end if;

  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Some fields are invalid', errors);
  end if;

  update public.profiles set
    people_visible = visible,
    people_city_id = case when visible then city else people_city_id end,
    people_from = d_from,
    people_until = d_until,
    people_listed_at = case when visible and (not people_visible or people_city_id is distinct from city
      or people_from is distinct from d_from or people_until is distinct from d_until)
      then now() else people_listed_at end,
    updated_at = now()
  where id = uid;
  return jsonb_build_object('data', public.me_json(uid));
end;
$$;

-- GET /v1/cities/:id/people?cursor&sport_id&level&when=now|soon. Signed-in active members only.
-- Lists opted-in, active members with an approved photo whose dates cover today (now) or start
-- within 30 days (soon); both when `when` is missing. Never a location below the city.
create function public.api_city_people(p_city_id text, p_cursor text, p_sport_id text, p_level text, p_when text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  page_size constant integer := 20;
  c public.cities;
  today date;
  cursor_at timestamptz;
  cursor_id uuid;
  rows_json jsonb;
  match_count integer;
  last_at timestamptz;
  last_id uuid;
  result jsonb;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'PROFILE_INCOMPLETE', 'Finish your profile to view members');
  end if;
  select * into c from public.cities where id = p_city_id and is_active and browsing_enabled;
  if c.id is null then return public.api_error(404, 'NOT_FOUND', 'City not found'); end if;
  if not public.rate_allow(uid, 'city_people', 60, interval '5 minutes') then
    return public.api_error(429, 'RATE_LIMITED', 'Too many requests. Wait a minute');
  end if;
  if p_sport_id is not null and not exists (select 1 from public.sports where id = p_sport_id) then
    return public.api_error(400, 'VALIDATION', 'Invalid filters', '{"sport_id": "invalid"}');
  end if;
  if p_level is not null and p_level not in ('beginner', 'intermediate', 'advanced') then
    return public.api_error(400, 'VALIDATION', 'Invalid filters', '{"level": "invalid"}');
  end if;
  if p_when is not null and p_when not in ('now', 'soon') then
    return public.api_error(400, 'VALIDATION', 'Invalid filters', '{"when": "invalid"}');
  end if;
  if nullif(p_cursor, '') is not null then
    begin
      cursor_at := to_timestamp(split_part(convert_from(decode(p_cursor, 'base64'), 'UTF8'), '/', 1)::numeric / 1000000);
      cursor_id := split_part(convert_from(decode(p_cursor, 'base64'), 'UTF8'), '/', 2)::uuid;
    exception when others then
      return public.api_error(400, 'VALIDATION', 'Invalid cursor', '{"cursor": "invalid"}');
    end;
  end if;
  today := (now() at time zone c.timezone)::date;

  with picked as (
    select p, row_number() over (order by p.people_listed_at desc, p.id desc) k
    from public.profiles p
    where p.people_visible and p.people_city_id = c.id and p.id <> uid
      and p.onboarding_state = 'complete' and public.actor_is_active(p.id)
      and not public.blocked_between(uid, p.id)
      and exists (select 1 from public.profile_photos ph where ph.owner_id = p.id and ph.review_status = 'approved')
      and (p.people_until is null or p.people_until >= today)
      and case p_when
        when 'now' then p.people_from is null or p.people_from <= today
        when 'soon' then p.people_from > today and p.people_from <= today + 30
        else p.people_from is null or p.people_from <= today + 30 end
      and (p_sport_id is null or exists (select 1 from public.profile_sports s
        where s.user_id = p.id and s.sport_id = p_sport_id and (p_level is null or s.skill_level = p_level)))
      and (p_level is null or p_sport_id is not null or exists (select 1 from public.profile_sports s
        where s.user_id = p.id and s.skill_level = p_level))
      and (cursor_id is null or (p.people_listed_at, p.id) < (cursor_at, cursor_id))
    order by p.people_listed_at desc, p.id desc
    limit page_size + 1
  )
  select jsonb_agg(jsonb_build_object(
      'id', (x.p).id,
      'first_name', split_part((x.p).display_name, ' ', 1),
      'photo_id', (select ph.id from public.profile_photos ph
        where ph.owner_id = (x.p).id and ph.review_status = 'approved' order by ph.slot limit 1),
      'sports', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id', s.sport_id, 'level', s.skill_level))
        order by s.sport_id) from public.profile_sports s where s.user_id = (x.p).id), '[]'),
      'here_from', (x.p).people_from,
      'here_until', (x.p).people_until,
      'about', left((x.p).about, 140)) order by x.k) filter (where x.k <= page_size),
    count(*), max((x.p).people_listed_at) filter (where x.k = page_size),
    (array_agg((x.p).id) filter (where x.k = page_size))[1]
  into rows_json, match_count, last_at, last_id
  from picked x;

  result := jsonb_build_object('data', coalesce(rows_json, '[]'));
  if match_count > page_size then
    result := result || jsonb_build_object('next_cursor', encode(convert_to(
      (extract(epoch from last_at) * 1000000)::bigint::text || '/' || last_id::text, 'UTF8'), 'base64'));
  end if;
  return result;
end;
$$;

-- POST /v1/events/:id/invites {user_id}. The host invites a member listed in People to an upcoming
-- published event. One invite per event and member (repeats change nothing); 20 a day per host.
create function public.api_event_invite(p_event_id uuid, p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  target public.profiles;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'PROFILE_INCOMPLETE', 'Finish your profile first');
  end if;
  select * into e from public.events
  where id = p_event_id and host_id = uid and status = 'published' and start_at > now()
    and moderation_visibility = 'visible';
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  select * into target from public.profiles where id = p_user_id;
  if target.id is null or target.id = uid or not target.people_visible
    or target.onboarding_state <> 'complete' or not public.actor_is_active(target.id)
    or public.blocked_between(uid, target.id) then
    return public.api_error(404, 'NOT_FOUND', 'Member not found');
  end if;
  if exists (select 1 from public.event_memberships
      where event_id = e.id and user_id = target.id and status in ('accepted', 'pending', 'waitlisted')) then
    return public.api_error(409, 'ALREADY_MEMBER', 'This member is already in the event');
  end if;
  if not public.rate_allow(uid, 'event_invite', 20, interval '1 day') then
    return public.api_error(429, 'RATE_LIMITED', 'You can send up to 20 invites a day');
  end if;
  perform public.event_notify(e.id, 'event_invite', 'invite:' || e.id, array[target.id]);
  return jsonb_build_object('data', jsonb_build_object('event_id', e.id, 'user_id', target.id));
end;
$$;

revoke execute on function public.rate_allow(uuid, text, integer, interval), public.me_json(uuid),
  public.skill_levels_json(uuid), public.api_me_update_profile_base(jsonb),
  public.api_me_update_profile(jsonb), public.api_me_update_people(jsonb),
  public.api_city_people(text, text, text, text, text), public.api_event_invite(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.api_me_update_profile(jsonb), public.api_me_update_people(jsonb),
  public.api_city_people(text, text, text, text, text), public.api_event_invite(uuid, uuid)
  to authenticated;
