-- Ticket 20: no city picker. GET /v1/events works without `city`: then a map area (bbox, up to
-- 60° per side) or a distance is required, and dates are each event's local days. With `city`
-- it works as before. Body copied from 20261110120000_discover_api.sql.

create or replace function public.api_events_search(p jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  member boolean := uid is not null and public.actor_is_active(uid);
  c public.cities;
  today date;
  date_from date;
  date_to date;
  t_from timestamptz;
  t_to timestamptz;
  sport_ids text[];
  lang text := p->>'language';
  beginner boolean := coalesce((p->>'beginner')::boolean, false);
  price text := p->>'price';
  available boolean := coalesce((p->>'available')::boolean, false);
  box extensions.geometry;
  -- A city search keeps the old 2° limit; a map-area search may show a whole region (200 at most).
  max_span float8 := case when p->>'city' is null then 60 else 2 end;
  center extensions.geography;
  radius_m integer;
  view text := coalesce(p->>'view', 'list');
  page_size integer := least(greatest(coalesce((p->>'limit')::integer, 20), 1), 100);
  cursor_start timestamptz;
  cursor_id uuid;
  errors jsonb := '{}';
  rows_json jsonb;
  match_count integer;
  last_start timestamptz;
  last_id uuid;
begin
  if p is null or jsonb_typeof(p) <> 'object' then
    return public.api_error(400, 'VALIDATION', 'Query must be an object');
  end if;

  if p->>'city' is not null then
    select * into c from public.cities where id = p->>'city' and is_active and browsing_enabled;
    if c.id is null then
      return public.api_error(400, 'VALIDATION', 'Unknown city', '{"city": "unknown"}');
    end if;
    today := (now() at time zone c.timezone)::date;
  else
    if not (p ? 'bbox' or p ? 'near') then
      return public.api_error(400, 'VALIDATION', 'A map area or a distance is required', '{"bbox": "required"}');
    end if;
    -- Days are each event's own local days; the earliest time zone may already be a day ahead.
    today := (now() at time zone 'UTC')::date - 1;
  end if;
  date_from := coalesce((p->>'from')::date, today);
  date_to := coalesce((p->>'to')::date, greatest(date_from, today) + case when c.id is null then 7 else 6 end);
  if date_to < date_from then
    errors := errors || '{"to": "before_from"}';
  elsif date_to - date_from > 89 then
    errors := errors || '{"to": "range_too_long"}';
  end if;
  if date_to < today then
    errors := errors || '{"to": "in_past"}';
  end if;

  if p ? 'sports' then
    select array_agg(x) into sport_ids from jsonb_array_elements_text(p->'sports') x;
    if cardinality(sport_ids) > 20 or exists (
        select 1 from unnest(sport_ids) s
        where not exists (select 1 from public.sports where id = s and is_active)) then
      errors := errors || '{"sports": "unknown"}';
    end if;
  end if;
  if lang is not null and lang !~ '^[a-z]{2,3}$' then
    errors := errors || '{"language": "invalid"}';
  end if;
  if price is not null and price not in ('free', 'paid') then
    errors := errors || '{"price": "invalid"}';
  end if;
  if view not in ('list', 'map') then
    errors := errors || '{"view": "invalid"}';
  end if;

  if p ? 'bbox' and p ? 'near' then
    errors := errors || '{"bbox": "bbox_or_near"}';
  elsif p ? 'bbox' then
    if (p#>>'{bbox,min_lat}')::float8 not between -90 and 90 or (p#>>'{bbox,max_lat}')::float8 not between -90 and 90
      or (p#>>'{bbox,min_lng}')::float8 not between -180 and 180 or (p#>>'{bbox,max_lng}')::float8 not between -180 and 180
      or (p#>>'{bbox,min_lat}')::float8 >= (p#>>'{bbox,max_lat}')::float8
      or (p#>>'{bbox,min_lng}')::float8 >= (p#>>'{bbox,max_lng}')::float8 then
      errors := errors || '{"bbox": "invalid"}';
    elsif (p#>>'{bbox,max_lat}')::float8 - (p#>>'{bbox,min_lat}')::float8 > max_span
      or (p#>>'{bbox,max_lng}')::float8 - (p#>>'{bbox,min_lng}')::float8 > max_span then
      errors := errors || '{"bbox": "too_large"}';
    else
      box := extensions.st_makeenvelope(
        (p#>>'{bbox,min_lng}')::float8, (p#>>'{bbox,min_lat}')::float8,
        (p#>>'{bbox,max_lng}')::float8, (p#>>'{bbox,max_lat}')::float8, 4326);
    end if;
  elsif p ? 'near' then
    radius_m := (p#>>'{near,radius_km}')::integer * 1000;
    if (p#>>'{near,lat}')::float8 not between -90 and 90 or (p#>>'{near,lng}')::float8 not between -180 and 180 then
      errors := errors || '{"near": "invalid"}';
    elsif radius_m is null or radius_m not in (2000, 5000, 10000, 25000) then
      errors := errors || '{"near": "radius"}';
    else
      center := extensions.st_setsrid(extensions.st_makepoint(
        (p#>>'{near,lng}')::float8, (p#>>'{near,lat}')::float8), 4326)::extensions.geography;
    end if;
  end if;

  if p ? 'cursor' and view = 'list' then
    begin
      cursor_start := to_timestamp(split_part(convert_from(decode(p->>'cursor', 'base64'), 'UTF8'), '/', 1)::numeric / 1000000);
      cursor_id := split_part(convert_from(decode(p->>'cursor', 'base64'), 'UTF8'), '/', 2)::uuid;
    exception when others then
      errors := errors || '{"cursor": "invalid"}';
    end;
  end if;

  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Invalid filters', errors);
  end if;

  if c.id is not null then
    t_from := date_from::timestamp at time zone c.timezone;
    t_to := (date_to + 1)::timestamp at time zone c.timezone;
  end if;

  with eligible as (
    select e, public.event_accepted_count(e.id) accepted
    from public.events e
    where (c.id is null or e.city_id = c.id) and e.status = 'published' and e.moderation_visibility = 'visible'
      and e.start_at > now()
      and case when c.id is not null then e.start_at >= t_from and e.start_at < t_to
        else (e.start_at at time zone e.timezone)::date between date_from and date_to end
      and (sport_ids is null or e.sport_id = any (sport_ids))
      and (lang is null or lang = any (e.event_languages))
      and (not beginner or e.beginner_friendly)
      and (price is null or (price = 'free') = (e.payment_mode = 'free'))
      and (box is null or extensions.st_intersects(e.location::extensions.geometry, box))
      and (center is null or extensions.st_dwithin(e.location, center, radius_m))
      and public.actor_is_active(e.host_id)
      and not public.blocked_between(uid, e.host_id)
  ), page as (
    select * from eligible el
    where (not available or (el.e).capacity > el.accepted)
      and (cursor_id is null or ((el.e).start_at, (el.e).id) > (cursor_start, cursor_id))
    order by (el.e).start_at, (el.e).id
    limit case when view = 'map' then 201 else page_size + 1 end
  ), numbered as (
    select page.*, row_number() over (order by (page.e).start_at, (page.e).id) n from page
  )
  select
    jsonb_agg(public.event_public_json(numbered.e, numbered.accepted)
      || case when member then jsonb_build_object('avatars', public.event_avatars((numbered.e).id, uid, 3))
         else '{}' end
      order by n) filter (where n <= case when view = 'map' then 200 else page_size end),
    count(*),
    max((numbered.e).start_at) filter (where n = page_size),
    (array_agg((numbered.e).id) filter (where n = page_size))[1]
  into rows_json, match_count, last_start, last_id
  from numbered;

  if view = 'map' then
    -- A capped answer is not the full picture: the app asks to zoom in.
    return jsonb_build_object('data', jsonb_build_object(
      'items', coalesce(rows_json, '[]'), 'capped', match_count > 200));
  end if;
  if match_count <= page_size then
    return jsonb_build_object('data', coalesce(rows_json, '[]'));
  end if;
  return jsonb_build_object('data', rows_json, 'next_cursor', encode(convert_to(
    (extract(epoch from last_start) * 1000000)::bigint::text || '/' || last_id::text, 'UTF8'), 'base64'));
end;
$$;
