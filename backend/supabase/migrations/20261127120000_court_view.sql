-- Ticket 22: who plays where.
-- 1. Roster items gain `level` in the event's sport (beginner|intermediate|advanced|null) for the
--    court view. api_event_detail body copied from 20261115120000_reports_blocks.sql.
-- 2. events.host_plays (default true): the host may organise without playing. Then the host
--    takes no place: event_accepted_count leaves them out, the host keeps chat and management.
--    event_write, event_editor_json and event_public_json copied from 20261126120000_auto_accept.sql.

alter table public.events add column host_plays boolean not null default true;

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

-- Places taken: accepted members, the host only when they play (ticket 22).
create or replace function public.event_accepted_count(p_event_id uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.event_memberships m join public.events e on e.id = m.event_id
  where m.event_id = p_event_id and m.status = 'accepted' and (m.role <> 'host' or e.host_plays)
$$;

create or replace function public.event_write(uid uuid, old public.events, p jsonb, p_create_key uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  allowed constant text[] := array[
    'title', 'description', 'sport_id', 'city_id', 'venue', 'start_at', 'end_at', 'capacity',
    'beginner_friendly', 'event_languages', 'equipment_notes', 'booking_status', 'payment_mode',
    'price_minor', 'currency', 'cancellation_note', 'waitlist_enabled', 'payment_instructions',
    'external_group_url', 'expected_version', 'auto_accept', 'host_plays'];
  iso_time constant text := '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})$';
  is_new boolean := old.id is null;
  e public.events;
  ep public.event_private;
  old_ep public.event_private;
  c public.cities;
  ven public.venues;
  errors jsonb := '{}';
  k text;
  v jsonb;
  s text;
  langs text[];
  max_len integer;
  accepted integer := 0;
  locked boolean := false;
begin
  for k in select jsonb_object_keys(p) loop
    if not (k = any (allowed)) then errors := errors || jsonb_build_object(k, 'unknown_field'); end if;
  end loop;
  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Unknown fields', errors);
  end if;

  if is_new then
    e.id := gen_random_uuid(); e.host_id := uid; e.create_key := p_create_key;
    e.capacity := 10; e.beginner_friendly := false; e.event_languages := '{}'; e.equipment_notes := '';
    e.price_minor := 0; e.payment_mode := 'free'; e.booking_status := 'not_needed';
    e.cancellation_note := ''; e.waitlist_enabled := false; e.auto_accept := true; e.host_plays := true; e.status := 'draft';
    e.moderation_visibility := 'visible'; e.version := 1; e.created_at := now(); e.updated_at := now();
    ep.event_id := e.id; ep.payment_instructions := ''; ep.updated_at := now();
  else
    e := old;
    select * into old_ep from public.event_private where event_id = old.id;
    ep := old_ep;
    if ep.event_id is null then
      ep.event_id := e.id; ep.payment_instructions := ''; ep.updated_at := now();
    end if;
    accepted := public.event_accepted_count(e.id);
    locked := e.status = 'published' and public.event_guest_count(e.id) > 0;
  end if;

  -- Texts: wrong type is "invalid", length outside the range is "length". Blank clears.
  foreach k in array array['title', 'description', 'equipment_notes', 'cancellation_note', 'payment_instructions'] loop
    continue when not p ? k;
    v := p -> k;
    if jsonb_typeof(v) not in ('string', 'null') then
      errors := errors || jsonb_build_object(k, 'invalid'); continue;
    end if;
    s := nullif(btrim(v #>> '{}'), '');
    max_len := case k when 'title' then 80 when 'description' then 2000
      when 'equipment_notes' then 300 when 'cancellation_note' then 500 else 1000 end;
    if char_length(s) > max_len or (k = 'title' and char_length(s) < 5) or (k = 'description' and char_length(s) < 20) then
      errors := errors || jsonb_build_object(k, 'length'); continue;
    end if;
    case k
      when 'title' then e.title := s;
      when 'description' then e.description := s;
      when 'equipment_notes' then e.equipment_notes := coalesce(s, '');
      when 'cancellation_note' then e.cancellation_note := coalesce(s, '');
      else ep.payment_instructions := coalesce(s, '');
    end case;
  end loop;

  if p ? 'sport_id' then
    s := case when jsonb_typeof(p->'sport_id') = 'string' then p->>'sport_id' end;
    if s is null and jsonb_typeof(p->'sport_id') = 'null' then e.sport_id := null;
    elsif exists (select 1 from public.sports where id = s and is_active) then e.sport_id := s;
    else errors := errors || '{"sport_id": "unknown"}';
    end if;
  end if;

  if p ? 'city_id' then
    s := case when jsonb_typeof(p->'city_id') = 'string' then p->>'city_id' end;
    select * into c from public.cities where id = s and is_active and publishing_enabled;
    if c.id is null then
      errors := errors || '{"city_id": "unknown"}';
    else
      e.city_id := c.id;
    end if;
  end if;
  -- Timezone and currency always follow the city, never the device.
  select * into c from public.cities where id = e.city_id;
  e.timezone := c.timezone;
  e.currency := c.currency;
  if p ? 'currency' and jsonb_typeof(p->'currency') <> 'null'
      and (c.id is null or p->>'currency' is distinct from c.currency) then
    errors := errors || '{"currency": "not_city_currency"}';
  end if;

  -- venue: {id} for a listed venue, or {name, address, lat, lng} for a pin the host placed.
  if p ? 'venue' then
    v := p -> 'venue';
    if jsonb_typeof(v) = 'null' then
      e.venue_id := null; e.venue_name := null; e.venue_address := null; e.location := null;
    elsif jsonb_typeof(v) <> 'object' then
      errors := errors || '{"venue": "invalid"}';
    elsif v ? 'id' then
      select * into ven from public.venues
      where id::text = v->>'id' and is_active and (source = 'admin' or created_by = uid);
      if ven.id is null then
        errors := errors || '{"venue": "unknown"}';
      else
        e.venue_id := ven.id; e.venue_name := ven.name; e.venue_address := ven.address; e.location := ven.location;
      end if;
    elsif jsonb_typeof(v->'name') is distinct from 'string' or char_length(btrim(v->>'name')) not between 1 and 120 then
      errors := errors || '{"venue": "name"}';
    elsif jsonb_typeof(v->'address') is distinct from 'string' or char_length(btrim(v->>'address')) not between 1 and 300 then
      errors := errors || '{"venue": "address"}';
    elsif jsonb_typeof(v->'lat') is distinct from 'number' or jsonb_typeof(v->'lng') is distinct from 'number'
        or (v->>'lat')::float8 not between -90 and 90 or (v->>'lng')::float8 not between -180 and 180 then
      errors := errors || '{"venue": "location"}';
    else
      e.venue_id := null; e.venue_name := btrim(v->>'name'); e.venue_address := btrim(v->>'address');
      e.location := extensions.st_setsrid(extensions.st_makepoint(
        (v->>'lng')::float8, (v->>'lat')::float8), 4326)::extensions.geography;
    end if;
  end if;
  if not errors ? 'venue' and e.location is not null and c.id is not null then
    select * into ven from public.venues where id = e.venue_id;
    if (ven.id is not null and ven.city_id <> c.id) or not extensions.st_dwithin(e.location,
        extensions.st_setsrid(extensions.st_makepoint(c.lng, c.lat), 4326)::extensions.geography, 50000) then
      errors := errors || '{"venue": "outside_city"}';
    end if;
  end if;

  foreach k in array array['start_at', 'end_at'] loop
    continue when not p ? k;
    v := p -> k;
    if jsonb_typeof(v) = 'null' then
      if k = 'start_at' then e.start_at := null; else e.end_at := null; end if;
    elsif jsonb_typeof(v) <> 'string' or v #>> '{}' !~ iso_time then
      errors := errors || jsonb_build_object(k, 'invalid');
    else
      begin
        if k = 'start_at' then e.start_at := (v #>> '{}')::timestamptz; else e.end_at := (v #>> '{}')::timestamptz; end if;
      exception when others then
        errors := errors || jsonb_build_object(k, 'invalid');
      end;
    end if;
  end loop;

  if p ? 'capacity' then
    v := p -> 'capacity';
    if jsonb_typeof(v) <> 'number' or v::text !~ '^\d{1,3}$' or v::text::integer not between 2 and 50 then
      errors := errors || '{"capacity": "range"}';
    elsif v::text::integer < accepted then
      errors := errors || '{"capacity": "below_accepted"}';
    elsif locked and v::text::integer < e.capacity then
      errors := errors || '{"capacity": "locked"}';
    else
      e.capacity := v::text::integer;
    end if;
  end if;

  foreach k in array array['beginner_friendly', 'waitlist_enabled', 'auto_accept', 'host_plays'] loop
    continue when not p ? k;
    if jsonb_typeof(p->k) <> 'boolean' then
      errors := errors || jsonb_build_object(k, 'invalid');
    elsif k = 'beginner_friendly' then e.beginner_friendly := (p->>k)::boolean;
    elsif k = 'waitlist_enabled' then e.waitlist_enabled := (p->>k)::boolean;
    elsif k = 'auto_accept' then e.auto_accept := (p->>k)::boolean;
    else e.host_plays := (p->>k)::boolean;
    end if;
  end loop;
  -- The host taking a place back needs a free one (accepted counts the host only when playing).
  if not is_new and e.host_plays and not old.host_plays and accepted + 1 > e.capacity then
    errors := errors || '{"host_plays": "full"}';
  end if;

  if p ? 'event_languages' then
    v := p -> 'event_languages';
    if jsonb_typeof(v) <> 'array' or exists (
        select 1 from jsonb_array_elements(v) x where jsonb_typeof(x) <> 'string' or x #>> '{}' !~ '^[a-z]{2,3}$') then
      errors := errors || '{"event_languages": "invalid"}';
    else
      select coalesce(array_agg(x order by n), '{}') into langs
      from (select x, min(n) n from jsonb_array_elements_text(v) with ordinality a(x, n) group by x) d;
      if cardinality(langs) > 5 then
        errors := errors || '{"event_languages": "too_many"}';
      else
        e.event_languages := langs;
      end if;
    end if;
  end if;

  if p ? 'booking_status' then
    if p->>'booking_status' = any (enum_range(null::public.booking_status)::text[]) then
      e.booking_status := (p->>'booking_status')::public.booking_status;
    else
      errors := errors || '{"booking_status": "invalid"}';
    end if;
  end if;
  if p ? 'payment_mode' then
    if p->>'payment_mode' = any (enum_range(null::public.payment_mode)::text[]) then
      e.payment_mode := (p->>'payment_mode')::public.payment_mode;
    else
      errors := errors || '{"payment_mode": "invalid"}';
    end if;
  end if;
  if p ? 'price_minor' then
    v := p -> 'price_minor';
    if jsonb_typeof(v) <> 'number' or v::text !~ '^\d{1,9}$' then
      errors := errors || '{"price_minor": "invalid"}';
    else
      e.price_minor := v::text::integer;
    end if;
  end if;
  -- A fixed per-person amount. Free means zero; paid needs a positive amount (checked at publish).
  if e.payment_mode = 'free' then e.price_minor := 0; end if;

  if p ? 'external_group_url' then
    v := p -> 'external_group_url';
    s := case when jsonb_typeof(v) = 'string' then nullif(btrim(v #>> '{}'), '') end;
    if jsonb_typeof(v) not in ('string', 'null') or (s is not null and public.external_group_type_of(s) is null) then
      errors := errors || '{"external_group_url": "not_allowed"}';
    else
      ep.external_group_url := s;
      ep.external_group_type := public.external_group_type_of(s);
    end if;
  end if;

  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Check the highlighted fields', errors);
  end if;

  if not is_new and old.status = 'published' then
    if locked then
      errors := jsonb_strip_nulls(jsonb_build_object(
        'sport_id', case when e.sport_id is distinct from old.sport_id then 'locked' end,
        'city_id', case when e.city_id is distinct from old.city_id then 'locked' end,
        'venue', case when e.venue_id is distinct from old.venue_id or e.venue_name is distinct from old.venue_name
          or e.venue_address is distinct from old.venue_address
          or extensions.st_astext(e.location::extensions.geometry) is distinct from extensions.st_astext(old.location::extensions.geometry)
          then 'locked' end,
        'start_at', case when e.start_at is distinct from old.start_at then 'locked' end,
        'end_at', case when e.end_at is distinct from old.end_at then 'locked' end,
        'payment_mode', case when e.payment_mode is distinct from old.payment_mode then 'locked' end,
        'price_minor', case when e.price_minor is distinct from old.price_minor then 'locked' end,
        'cancellation_note', case when e.cancellation_note is distinct from old.cancellation_note then 'locked' end));
      if errors <> '{}' then
        return public.api_error(409, 'EVENT_LOCKED',
          'Someone has already joined. Cancel and create a new event to change these details', errors);
      end if;
    end if;
    errors := public.event_publish_errors(e);
    -- Unchanged times of an upcoming event stay valid even past the 90-day window.
    if e.start_at = old.start_at and e.end_at = old.end_at then
      errors := errors - 'start_at' - 'end_at';
    end if;
  elsif p ? 'start_at' or p ? 'end_at' then
    errors := public.event_time_errors(e);
  end if;
  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Check the highlighted fields', errors);
  end if;

  if is_new then
    insert into public.events values (e.*);
    insert into public.event_private values (ep.*);
    return jsonb_build_object('data', public.event_editor_json(e));
  end if;

  if to_jsonb(e) = to_jsonb(old) and to_jsonb(ep) is not distinct from to_jsonb(old_ep) then
    return jsonb_build_object('data', public.event_editor_json(e));
  end if;
  e.version := old.version + 1;
  e.updated_at := now();
  update public.events set
    title = e.title, description = e.description, sport_id = e.sport_id, city_id = e.city_id,
    venue_id = e.venue_id, venue_name = e.venue_name, venue_address = e.venue_address, location = e.location,
    start_at = e.start_at, end_at = e.end_at, timezone = e.timezone, capacity = e.capacity,
    beginner_friendly = e.beginner_friendly, event_languages = e.event_languages,
    equipment_notes = e.equipment_notes, price_minor = e.price_minor, currency = e.currency,
    payment_mode = e.payment_mode, booking_status = e.booking_status,
    cancellation_note = e.cancellation_note, waitlist_enabled = e.waitlist_enabled, auto_accept = e.auto_accept,
    host_plays = e.host_plays, version = e.version, updated_at = e.updated_at
  where id = e.id;
  insert into public.event_private (event_id, payment_instructions, external_group_type, external_group_url, updated_at)
  values (e.id, ep.payment_instructions, ep.external_group_type, ep.external_group_url, now())
  on conflict (event_id) do update set
    payment_instructions = excluded.payment_instructions, external_group_type = excluded.external_group_type,
    external_group_url = excluded.external_group_url, updated_at = now();

  if e.status = 'published' then
    perform public.event_notify(e.id, 'event_updated', 'event_updated:' || e.id || ':' || e.version,
      public.event_audience(e.id));
  end if;
  return jsonb_build_object('data', public.event_editor_json(e));
end;
$$;

create or replace function public.event_editor_json(e public.events)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', e.id, 'status', e.status, 'version', e.version,
    'title', e.title, 'description', e.description, 'sport_id', e.sport_id, 'city_id', e.city_id,
    'venue', case when e.location is null then null else jsonb_build_object(
      'id', e.venue_id, 'name', e.venue_name, 'address', e.venue_address,
      'lat', extensions.st_y(e.location::extensions.geometry),
      'lng', extensions.st_x(e.location::extensions.geometry)) end,
    'start_at', e.start_at, 'end_at', e.end_at, 'timezone', e.timezone,
    'capacity', e.capacity, 'beginner_friendly', e.beginner_friendly,
    'event_languages', to_jsonb(e.event_languages), 'equipment_notes', e.equipment_notes,
    'booking_status', e.booking_status, 'payment_mode', e.payment_mode,
    'price_minor', e.price_minor, 'currency', e.currency, 'cancellation_note', e.cancellation_note,
    'waitlist_enabled', e.waitlist_enabled, 'auto_accept', e.auto_accept, 'host_plays', e.host_plays,
    'payment_instructions', coalesce(ep.payment_instructions, ''),
    'external_group_type', ep.external_group_type, 'external_group_url', ep.external_group_url,
    'participant_count', public.event_accepted_count(e.id),
    'locked', e.status = 'published' and public.event_guest_count(e.id) > 0,
    'editable', e.status = 'draft' or (e.status = 'published' and e.start_at > now()),
    'published_at', e.published_at, 'cancelled_at', e.cancelled_at, 'cancel_reason', e.cancel_reason,
    'updated_at', e.updated_at)
  from (select 1) one left join public.event_private ep on ep.event_id = e.id
$$;

create or replace function public.event_public_json(e public.events, accepted integer)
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
    'auto_accept', e.auto_accept, 'host_plays', e.host_plays, 'status', e.status, 'participant_count', accepted, 'spots_left', greatest(e.capacity - accepted, 0))
$$;
