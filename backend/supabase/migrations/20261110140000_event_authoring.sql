-- SC-05 event authoring: venues for the picker, drafts, editing with expected_version and locked
-- commitments, publication, cancellation and draft deletion. Every rule is checked here against
-- the server clock, so a changed device clock or a direct RPC call cannot bypass it.

alter table public.events
  add column create_key uuid,
  add column cancel_reason text check (char_length(cancel_reason) between 1 and 500);
-- A retried POST /v1/events (same Idempotency-Key) returns the draft it already created.
create unique index events_host_create_key on public.events (host_id, create_key) where create_key is not null;

-- Telegram/WhatsApp group invites only: exact hostnames, no port, query, userinfo or other
-- subdomains. The link is stored as text and never fetched.
create function public.external_group_type_of(url text)
returns public.external_group_type
language sql
immutable
set search_path = ''
as $$
  select case
    when url ~ '^https://t\.me/[A-Za-z0-9_+/-]+$' then 'telegram'::public.external_group_type
    when url ~ '^https://chat\.whatsapp\.com/[A-Za-z0-9_-]+$' then 'whatsapp'::public.external_group_type
  end
$$;

-- Time rules for whatever times are set: future start within 90 days, 15 minutes to 12 hours long.
create function public.event_time_errors(e public.events)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'start_at', case
      when e.start_at is null then null
      when e.start_at <= now() then 'in_past'
      when e.start_at > now() + interval '90 days' then 'too_far' end,
    'end_at', case
      when e.start_at is null or e.end_at is null then null
      when e.end_at <= e.start_at then 'before_start'
      when e.end_at < e.start_at + interval '15 minutes' then 'too_short'
      when e.end_at > e.start_at + interval '12 hours' then 'too_long' end))
$$;

-- Everything a published event must have. Field-level checks already ran when the draft was saved.
create function public.event_publish_errors(e public.events)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  errors jsonb := public.event_time_errors(e);
  c public.cities;
begin
  if e.title is null then errors := errors || '{"title": "required"}'; end if;
  if e.description is null then errors := errors || '{"description": "required"}'; end if;
  if e.sport_id is null then errors := errors || '{"sport_id": "required"}'; end if;
  if e.city_id is null then errors := errors || '{"city_id": "required"}'; end if;
  if e.venue_name is null or e.location is null then errors := errors || '{"venue": "required"}'; end if;
  if e.start_at is null then errors := errors || '{"start_at": "required"}'; end if;
  if e.end_at is null then errors := errors || '{"end_at": "required"}'; end if;
  if cardinality(e.event_languages) = 0 then errors := errors || '{"event_languages": "required"}'; end if;
  if e.payment_mode <> 'free' and e.price_minor <= 0 then errors := errors || '{"price_minor": "required"}'; end if;
  select * into c from public.cities where id = e.city_id;
  if c.id is not null and not (c.is_active and c.publishing_enabled) then
    errors := errors || '{"city_id": "not_open"}';
  end if;
  return errors;
end;
$$;

-- Accepted members other than the host. Any of them locks the event's commitments.
create function public.event_guest_count(p_event_id uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.event_memberships
  where event_id = p_event_id and status = 'accepted' and role = 'participant'
$$;

-- The host's own view, used by the editor and returned by every authoring command.
create function public.event_editor_json(e public.events)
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
    'waitlist_enabled', e.waitlist_enabled,
    'payment_instructions', coalesce(ep.payment_instructions, ''),
    'external_group_type', ep.external_group_type, 'external_group_url', ep.external_group_url,
    'participant_count', public.event_accepted_count(e.id),
    'locked', e.status = 'published' and public.event_guest_count(e.id) > 0,
    'editable', e.status = 'draft' or (e.status = 'published' and e.start_at > now()),
    'published_at', e.published_at, 'cancelled_at', e.cancelled_at, 'cancel_reason', e.cancel_reason,
    'updated_at', e.updated_at)
  from (select 1) one left join public.event_private ep on ep.event_id = e.id
$$;

-- One in-app notification plus one push job per recipient. The outbox key makes a retried
-- command a no-op, and the notification row exists even when push is unavailable (SC-09 delivers).
create function public.event_notify(p_event_id uuid, p_type text, p_key text, recipients uuid[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r uuid;
begin
  foreach r in array coalesce(recipients, '{}') loop
    if public.outbox_enqueue(p_key || ':' || r, 'push',
        jsonb_build_object('user_id', r, 'event_id', p_event_id, 'type', p_type)) is not null then
      insert into public.notifications (owner_id, event_id, type) values (r, p_event_id, p_type);
    end if;
  end loop;
end;
$$;

-- Members who hear about changes: accepted participants and open requests.
create function public.event_audience(p_event_id uuid)
returns uuid[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(user_id order by user_id), '{}') from public.event_memberships
  where event_id = p_event_id and role = 'participant' and status in ('accepted', 'pending', 'waitlisted')
$$;

-- Shared by POST /v1/events (p_event_id null) and PATCH /v1/events/:id (row already locked by
-- the caller). Applies the fields present in p, validates them and saves. Drafts may be
-- incomplete; a published event must stay complete, and once someone other than the host is
-- accepted its commitments (sport, city, venue, times, price, cancellation terms) are fixed.
create function public.event_write(uid uuid, old public.events, p jsonb, p_create_key uuid)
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
    'external_group_url', 'expected_version'];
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
    e.cancellation_note := ''; e.waitlist_enabled := false; e.status := 'draft';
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

  foreach k in array array['beginner_friendly', 'waitlist_enabled'] loop
    continue when not p ? k;
    if jsonb_typeof(p->k) <> 'boolean' then
      errors := errors || jsonb_build_object(k, 'invalid');
    elsif k = 'beginner_friendly' then e.beginner_friendly := (p->>k)::boolean;
    else e.waitlist_enabled := (p->>k)::boolean;
    end if;
  end loop;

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
    cancellation_note = e.cancellation_note, waitlist_enabled = e.waitlist_enabled,
    version = e.version, updated_at = e.updated_at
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

-- Who may author: a signed-in, active member whose profile is ready to take part.
create function public.event_author_error(uid uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when uid is null then public.api_error(401, 'UNAUTHENTICATED', 'Sign in required')
    when not public.actor_is_active(uid) then public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active')
    when not coalesce((public.me_json(uid)->'participation'->>'ready')::boolean, false)
      then public.api_error(403, 'PROFILE_INCOMPLETE', 'Complete your profile to host events')
  end
$$;

-- POST /v1/events (Idempotency-Key header → p_idempotency_key)
create function public.api_event_create(payload jsonb, p_idempotency_key uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  err jsonb := public.event_author_error(uid);
  e public.events;
begin
  if err is not null then return err; end if;
  if p_idempotency_key is null then
    return public.api_error(400, 'VALIDATION', 'Idempotency-Key header required');
  end if;
  if payload is null or jsonb_typeof(payload) <> 'object' then
    return public.api_error(400, 'VALIDATION', 'Body must be a JSON object');
  end if;
  -- Serializes this host's creates, so a parallel retry cannot slip past the lookup below.
  perform pg_advisory_xact_lock(hashtextextended('event_create:' || uid, 0));
  select * into e from public.events where host_id = uid and create_key = p_idempotency_key;
  if e.id is not null then
    return jsonb_build_object('data', public.event_editor_json(e));
  end if;
  if (select count(*) from public.events where host_id = uid and status = 'draft') >= 20 then
    return public.api_error(429, 'TOO_MANY_DRAFTS', 'Delete or publish some drafts first');
  end if;
  return public.event_write(uid, null, payload - 'expected_version', p_idempotency_key);
end;
$$;

-- Loads the host's own event for a command, locked so that edits and admissions (SC-06) queue
-- behind each other. Anyone else gets 404.
create function public.event_for_host(p_event_id uuid, uid uuid)
returns public.events
language sql
security definer
set search_path = ''
as $$
  select * from public.events where id = p_event_id and host_id = uid for update
$$;

-- PATCH /v1/events/:id {expected_version, ...fields}
create function public.api_event_update(p_event_id uuid, payload jsonb)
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
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  if payload is null or jsonb_typeof(payload) <> 'object' then
    return public.api_error(400, 'VALIDATION', 'Body must be a JSON object');
  end if;
  e := public.event_for_host(p_event_id, uid);
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if jsonb_typeof(payload->'expected_version') is distinct from 'number' then
    return public.api_error(400, 'VALIDATION', 'expected_version required', '{"expected_version": "required"}');
  end if;
  if (payload->>'expected_version')::numeric <> e.version then
    return public.api_error(409, 'VERSION_CONFLICT', 'This event was changed elsewhere. Reload and try again',
      jsonb_build_object('expected_version', 'stale', 'current_version', e.version::text));
  end if;
  if e.status = 'cancelled' then
    return public.api_error(409, 'EVENT_CANCELLED', 'Cancelled events cannot be edited');
  end if;
  if e.status <> 'draft' and e.start_at <= now() then
    return public.api_error(409, 'EVENT_STARTED', 'Events cannot be edited after they start');
  end if;
  return public.event_write(uid, e, payload, null);
end;
$$;

-- POST /v1/events/:id/publish {expected_version?}. One transaction creates the host membership
-- and the event chat. Publishing a published event returns it again, so retries are safe.
create function public.api_event_publish(p_event_id uuid, p_expected_version integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  err jsonb := public.event_author_error(uid);
  e public.events;
  errors jsonb;
  new_venue uuid;
begin
  if err is not null then return err; end if;
  e := public.event_for_host(p_event_id, uid);
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if e.status = 'published' then
    return jsonb_build_object('data', public.event_editor_json(e));
  end if;
  if e.status <> 'draft' then
    return public.api_error(409, 'EVENT_CANCELLED', 'Cancelled events cannot be published');
  end if;
  if p_expected_version is not null and p_expected_version <> e.version then
    return public.api_error(409, 'VERSION_CONFLICT', 'This draft was changed elsewhere. Review it again',
      jsonb_build_object('expected_version', 'stale', 'current_version', e.version::text));
  end if;
  errors := public.event_publish_errors(e);
  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Complete the highlighted fields', errors);
  end if;
  if (select count(*) from public.events where host_id = uid and published_at > now() - interval '1 day') >= 5 then
    return public.api_error(429, 'RATE_LIMITED', 'You can publish up to 5 events a day');
  end if;

  -- A pin the host placed becomes their own venue, offered again in their picker.
  if e.venue_id is null then
    insert into public.venues (city_id, name, address, location, source, created_by)
    values (e.city_id, e.venue_name, e.venue_address, e.location, 'manual', uid)
    returning id into new_venue;
  end if;
  update public.events
  set status = 'published', published_at = now(), venue_id = coalesce(new_venue, venue_id), updated_at = now()
  where id = e.id
  returning * into e;
  insert into public.event_memberships (event_id, user_id, role, status, decided_at)
  values (e.id, uid, 'host', 'accepted', now())
  on conflict (event_id, user_id) do nothing;
  insert into public.chat_reads (event_id, user_id) values (e.id, uid) on conflict do nothing;
  return jsonb_build_object('data', public.event_editor_json(e));
end;
$$;

-- POST /v1/events/:id/cancel {reason}. Allowed until the event ends. Open requests expire,
-- everyone involved is notified once, payment records stay as they were (refunds are between
-- members and the host). Cancelling again returns the cancelled event.
create function public.api_event_cancel(p_event_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  reason text := nullif(btrim(p_reason), '');
  audience uuid[];
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  e := public.event_for_host(p_event_id, uid);
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if e.status = 'cancelled' then
    return jsonb_build_object('data', public.event_editor_json(e));
  end if;
  if e.status = 'draft' then
    return public.api_error(409, 'EVENT_IS_DRAFT', 'Drafts are deleted, not cancelled');
  end if;
  if e.status = 'completed' or e.end_at <= now() then
    return public.api_error(409, 'EVENT_ENDED', 'This event has already ended');
  end if;
  if reason is null or char_length(reason) > 500 then
    return public.api_error(400, 'VALIDATION', 'Give a reason (up to 500 characters)', '{"reason": "length"}');
  end if;

  audience := public.event_audience(e.id);
  update public.event_memberships set status = 'expired', decided_at = now()
  where event_id = e.id and status in ('pending', 'waitlisted');
  update public.events
  set status = 'cancelled', cancelled_at = now(), cancel_reason = reason, version = version + 1, updated_at = now()
  where id = e.id
  returning * into e;
  perform public.event_notify(e.id, 'event_cancelled', 'event_cancelled:' || e.id, audience);
  return jsonb_build_object('data', public.event_editor_json(e));
end;
$$;

-- DELETE /v1/events/:id — drafts only; published events are cancelled instead.
create function public.api_event_delete(p_event_id uuid)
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
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if e.status <> 'draft' then
    return public.api_error(409, 'EVENT_NOT_DRAFT', 'Published events are cancelled, not deleted');
  end if;
  delete from public.events where id = e.id;
  return jsonb_build_object('data', jsonb_build_object('id', e.id, 'deleted', true));
end;
$$;

-- GET /v1/events/:id/edit — the editor's view, host only.
create function public.api_event_edit(p_event_id uuid)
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
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  select * into e from public.events where id = p_event_id and host_id = uid;
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  return jsonb_build_object('data', public.event_editor_json(e));
end;
$$;

-- GET /v1/me/events?section=hosting — the host's drafts and upcoming or running events.
-- SC-07 adds the other sections and paging.
create function public.api_me_events(p_section text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if p_section is distinct from 'hosting' then
    return public.api_error(400, 'VALIDATION', 'Unknown section', '{"section": "invalid"}');
  end if;
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(public.event_editor_json(e)
      order by e.status <> 'draft', case when e.status = 'draft' then e.updated_at end desc, e.start_at, e.id)
    from public.events e
    where e.host_id = uid and (e.status = 'draft' or (e.status = 'published' and e.end_at > now()))), '[]'));
end;
$$;

-- GET /v1/venues?city_id=&q= — curated venues plus the caller's own earlier pins.
create function public.api_venues(p_city_id text, p_q text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  q text := nullif(btrim(p_q), '');
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not exists (select 1 from public.cities where id = p_city_id and is_active) then
    return public.api_error(400, 'VALIDATION', 'Unknown city', '{"city_id": "unknown"}');
  end if;
  if char_length(q) > 60 then
    return public.api_error(400, 'VALIDATION', 'Search is too long', '{"q": "length"}');
  end if;
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(jsonb_build_object(
        'id', v.id, 'name', v.name, 'address', v.address, 'source', v.source,
        'lat', extensions.st_y(v.location::extensions.geometry),
        'lng', extensions.st_x(v.location::extensions.geometry))
      order by v.source = 'admin' desc, v.name, v.id)
    from (
      select * from public.venues v
      where v.city_id = p_city_id and v.is_active and (v.source = 'admin' or v.created_by = uid)
        and (q is null or v.name ilike '%' || replace(replace(replace(q, '\', '\\'), '%', '\%'), '_', '\_') || '%'
          or v.address ilike '%' || replace(replace(replace(q, '\', '\\'), '%', '\%'), '_', '\_') || '%')
      order by v.source = 'admin' desc, v.name, v.id
      limit 50) v), '[]'));
end;
$$;

-- Event details also show why an event was cancelled.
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
    'cancellation_note', e.cancellation_note, 'cancelled_at', e.cancelled_at,
    'cancel_reason', e.cancel_reason, 'version', e.version,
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

revoke execute on function public.external_group_type_of(text), public.event_time_errors(public.events),
  public.event_publish_errors(public.events), public.event_guest_count(uuid),
  public.event_editor_json(public.events), public.event_notify(uuid, text, text, uuid[]),
  public.event_audience(uuid), public.event_write(uuid, public.events, jsonb, uuid),
  public.event_author_error(uuid), public.event_for_host(uuid, uuid),
  public.api_event_create(jsonb, uuid), public.api_event_update(uuid, jsonb),
  public.api_event_publish(uuid, integer), public.api_event_cancel(uuid, text),
  public.api_event_delete(uuid), public.api_event_edit(uuid), public.api_me_events(text),
  public.api_venues(text, text)
  from public, anon, authenticated;
grant execute on function public.api_event_create(jsonb, uuid), public.api_event_update(uuid, jsonb),
  public.api_event_publish(uuid, integer), public.api_event_cancel(uuid, text),
  public.api_event_delete(uuid), public.api_event_edit(uuid), public.api_me_events(text),
  public.api_venues(text, text)
  to authenticated;
