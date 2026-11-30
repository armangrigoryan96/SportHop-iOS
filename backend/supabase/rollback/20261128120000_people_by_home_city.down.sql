-- Reverts 20261128120000_people_by_home_city.sql: People is opt-in again (off by default).
-- Members who were listed only by their home city are switched off again.

drop index if exists public.profiles_people_home;
drop index if exists public.profiles_people_stay;
update public.profiles set people_visible = false where people_visible and people_city_id is null;
alter table public.profiles alter column people_visible set default false;
alter table public.profiles alter column people_listed_at drop default;
alter table public.profiles add check (not people_visible or people_city_id is not null);
create index profiles_people on public.profiles (people_city_id, people_listed_at desc, id) where people_visible;

-- PUT /v1/me/people {visible, city_id?, from?, until?}. city_id defaults to the home city and must
-- be a browsable city. Dates are local calendar days; until can't be in the past.
create or replace function public.api_me_update_people(payload jsonb)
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

-- Same as 20261122120000_people.sql, without the approved-photo filter.
create or replace function public.api_city_people(p_city_id text, p_cursor text, p_sport_id text, p_level text, p_when text)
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
