-- SC-04 discovery: event search for the list and the map, and event details with the viewer's
-- call to action. List and map share one eligibility query, so the same filters give the same
-- event IDs. Guests get counts only; rosters and avatars need a signed-in, active member.

-- Blocks hide people in both directions.
create function public.blocked_between(a uuid, b uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select a is not null and b is not null and exists (
    select 1 from public.blocks
    where (blocker_id = a and blocked_id = b) or (blocker_id = b and blocked_id = a))
$$;

-- First approved photo is the avatar.
create function public.member_avatar(uid uuid)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select id from public.profile_photos
  where owner_id = uid and review_status = 'approved'
  order by slot limit 1
$$;

-- Capacity includes the host, who is an accepted member.
create function public.event_accepted_count(p_event_id uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.event_memberships where event_id = p_event_id and status = 'accepted'
$$;

-- Fields shared by list items, map markers and the details screen. Never private fields.
create function public.event_public_json(e public.events, accepted integer)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', e.id, 'title', e.title, 'sport_id', e.sport_id, 'city_id', e.city_id,
    'venue_name', e.venue_name, 'venue_address', e.venue_address,
    'location', jsonb_build_object(
      'lat', extensions.st_y(e.location::extensions.geometry),
      'lng', extensions.st_x(e.location::extensions.geometry)),
    'start_at', e.start_at, 'end_at', e.end_at, 'timezone', e.timezone,
    'beginner_friendly', e.beginner_friendly, 'event_languages', to_jsonb(e.event_languages),
    'price_minor', e.price_minor, 'currency', e.currency, 'payment_mode', e.payment_mode,
    'booking_status', e.booking_status, 'capacity', e.capacity, 'waitlist_enabled', e.waitlist_enabled,
    'status', e.status, 'participant_count', accepted, 'spots_left', greatest(e.capacity - accepted, 0))
$$;

-- Avatars of accepted members for the preview stack: members only, blocked people left out.
create function public.event_avatars(p_event_id uuid, viewer uuid, max_count integer)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(a.photo_id order by a.host desc, a.created_at), '[]')
  from (
    select public.member_avatar(m.user_id) photo_id, m.role = 'host' host, m.created_at
    from public.event_memberships m
    where m.event_id = p_event_id and m.status = 'accepted'
      and public.member_avatar(m.user_id) is not null
      and not public.blocked_between(viewer, m.user_id)
    order by m.role = 'host' desc, m.created_at
    limit max_count) a
$$;

-- GET /v1/events
-- p: city (required), from/to (YYYY-MM-DD in the city's timezone; default the next 7 days,
-- at most 90), sports[], language, beginner, price free|paid, available, and either
-- bbox {min_lat,min_lng,max_lat,max_lng} or near {lat,lng,radius_km 2|5|10|25}.
-- view=list pages by (start_at, id), 20 per page; view=map returns at most 200 items and says
-- when there are more.
create function public.api_events_search(p jsonb)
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

  select * into c from public.cities where id = p->>'city' and is_active and browsing_enabled;
  if c.id is null then
    return public.api_error(400, 'VALIDATION', 'Unknown city', '{"city": "unknown"}');
  end if;
  today := (now() at time zone c.timezone)::date;
  date_from := coalesce((p->>'from')::date, today);
  date_to := coalesce((p->>'to')::date, greatest(date_from, today) + 6);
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
    elsif (p#>>'{bbox,max_lat}')::float8 - (p#>>'{bbox,min_lat}')::float8 > 2
      or (p#>>'{bbox,max_lng}')::float8 - (p#>>'{bbox,min_lng}')::float8 > 2 then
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

  t_from := date_from::timestamp at time zone c.timezone;
  t_to := (date_to + 1)::timestamp at time zone c.timezone;

  with eligible as (
    select e, public.event_accepted_count(e.id) accepted
    from public.events e
    where e.city_id = c.id and e.status = 'published' and e.moderation_visibility = 'visible'
      and e.start_at > now() and e.start_at >= t_from and e.start_at < t_to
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

-- What the viewer can do on the event screen. One answer from the server, so the app never
-- recomputes membership rules. Joining actions themselves arrive with SC-06.
create function public.event_viewer_action(e public.events, uid uuid, accepted integer)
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
    when st = 'pending' then 'pending'
    when st = 'waitlisted' then 'waitlisted'
    when e.start_at <= now() then 'started'
    when uid is null then 'sign_in'
    when not coalesce((public.me_json(uid)->'participation'->>'ready')::boolean, false) then 'complete_profile'
    when st in ('declined', 'removed') then 'unavailable'
    when accepted >= e.capacity and e.waitlist_enabled then 'join_waitlist'
    when accepted >= e.capacity then 'full'
    else 'request'
  end;
end;
$$;

-- GET /v1/events/:id — also answers for ended and cancelled events, so old links show their
-- state. Drafts belong to the host; hidden events and blocked hosts answer 404.
create function public.api_event_detail(p_event_id uuid)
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

  return jsonb_build_object('data', public.event_public_json(e, accepted) || jsonb_build_object(
    'description', e.description, 'equipment_notes', e.equipment_notes,
    'cancellation_note', e.cancellation_note, 'cancelled_at', e.cancelled_at, 'version', e.version,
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
    'viewer', jsonb_build_object(
      'action', public.event_viewer_action(e, uid, accepted),
      'membership_status', case when uid is not null then
        (select status from public.event_memberships where event_id = e.id and user_id = uid) end)));
end;
$$;

revoke execute on function public.blocked_between(uuid, uuid), public.member_avatar(uuid),
  public.event_accepted_count(uuid), public.event_public_json(public.events, integer),
  public.event_avatars(uuid, uuid, integer), public.api_events_search(jsonb),
  public.event_viewer_action(public.events, uuid, integer), public.api_event_detail(uuid)
  from public, anon, authenticated;
grant execute on function public.api_events_search(jsonb), public.api_event_detail(uuid) to anon, authenticated;
