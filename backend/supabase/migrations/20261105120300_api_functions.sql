-- Functions behind the `api` Edge Function routes. Business rules live here so they hold even
-- if someone calls PostgREST RPC directly. Each function returns either {"data": …} or
-- {"error": {"status", "code", "message", "field_errors"?}}; expected errors are returned,
-- not raised, so side effects such as an age rejection are committed.

create function public.api_error(status integer, code text, message text, field_errors jsonb default null)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select jsonb_build_object('error', jsonb_strip_nulls(jsonb_build_object(
    'status', status, 'code', code, 'message', message, 'field_errors', field_errors)))
$$;

-- GET /v1/config (public)
create function public.api_config()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object('data', jsonb_build_object(
    'cities', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id, 'names', c.names, 'country_code', c.country_code, 'timezone', c.timezone,
        'currency', c.currency, 'location', jsonb_build_object('lat', c.lat, 'lng', c.lng),
        'browsing_enabled', c.browsing_enabled, 'publishing_enabled', c.publishing_enabled)
        order by c.sort_order, c.id)
      from public.cities c where c.is_active), '[]'::jsonb),
    'sports', coalesce((
      select jsonb_agg(jsonb_build_object('id', s.id, 'names', s.names) order by s.sort_order, s.id)
      from public.sports s where s.is_active), '[]'::jsonb),
    'supported_ui_languages', '["en", "ru"]'::jsonb,
    'feature_flags', coalesce((select jsonb_object_agg(f.name, f.enabled) from public.feature_flags f), '{}'::jsonb),
    'legal_documents', coalesce((
      select jsonb_object_agg(d.kind, jsonb_build_object('version', d.version, 'url', d.url))
      from public.legal_documents d where d.is_current), '{}'::jsonb)
  ))
$$;

create function public.current_legal_version(doc_kind text)
returns text
language sql
stable
set search_path = ''
as $$
  select version from public.legal_documents where kind = doc_kind and is_current
$$;

-- The signed-in user's own view: onboarding progress and participation readiness.
-- Contains no DOB or email (the app never needs them back).
create function public.me_json(uid uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  ap public.account_private;
  p public.profiles;
  sports jsonb;
  languages jsonb;
  countries jsonb;
  photos jsonb;
  has_approved_photo boolean;
  has_pending_photo boolean;
  age_verified boolean;
  needs_consent boolean;
  profile_missing text[] := '{}';
  participation_missing text[] := '{}';
  next_step text;
begin
  select * into ap from public.account_private where user_id = uid;
  select * into p from public.profiles where id = uid;
  if ap.user_id is null or p.id is null then
    return null;
  end if;

  select coalesce(jsonb_agg(sport_id order by sport_id), '[]') into sports
    from public.profile_sports where user_id = uid;
  select coalesce(jsonb_agg(language_code order by language_code), '[]') into languages
    from public.profile_languages where user_id = uid;
  select coalesce(jsonb_agg(country_code order by country_code), '[]') into countries
    from public.profile_countries_played where user_id = uid;
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
      'id', id, 'slot', slot, 'review_status', review_status, 'rejection_reason', rejection_reason))
      order by slot), '[]')
    into photos from public.profile_photos where owner_id = uid;
  select coalesce(bool_or(review_status = 'approved'), false), coalesce(bool_or(review_status = 'pending'), false)
    into has_approved_photo, has_pending_photo
    from public.profile_photos where owner_id = uid;

  age_verified := ap.date_of_birth is not null and ap.adult_confirmed_at is not null;
  needs_consent := age_verified and (
    ap.terms_version is distinct from public.current_legal_version('terms')
    or ap.privacy_version is distinct from public.current_legal_version('privacy')
    or ap.guidelines_version is distinct from public.current_legal_version('guidelines'));

  if p.display_name is null then profile_missing := array_append(profile_missing, 'display_name'); end if;
  if p.home_city_id is null then profile_missing := array_append(profile_missing, 'home_city'); end if;
  if jsonb_array_length(sports) = 0 then profile_missing := array_append(profile_missing, 'sports'); end if;
  if jsonb_array_length(languages) = 0 then profile_missing := array_append(profile_missing, 'languages'); end if;

  if not age_verified then participation_missing := array_append(participation_missing, 'age_verification'); end if;
  if needs_consent then participation_missing := array_append(participation_missing, 'consent'); end if;
  participation_missing := participation_missing || profile_missing;
  if not has_approved_photo then participation_missing := array_append(participation_missing, 'approved_photo'); end if;

  next_step := case
    when ap.account_state = 'age_rejected' then 'blocked'
    when not age_verified then 'age_gate'
    when needs_consent then 'consent_update'
    when cardinality(profile_missing) > 0 then 'profile'
    when jsonb_array_length(photos) = 0 and not ('photos' = any (ap.skipped_steps)) then 'photos'
    when p.about = '' and not ('about' = any (ap.skipped_steps)) then 'about'
    else 'done'
  end;

  return jsonb_build_object(
    'id', uid,
    'account_state', ap.account_state,
    'onboarding', jsonb_build_object(
      'state', p.onboarding_state,
      'next_step', next_step,
      'age_verified', age_verified,
      'skipped_steps', to_jsonb(ap.skipped_steps),
      'accepted', jsonb_build_object(
        'terms', ap.terms_version, 'privacy', ap.privacy_version, 'guidelines', ap.guidelines_version),
      'profile_missing', to_jsonb(profile_missing)),
    'profile', jsonb_build_object(
      'display_name', p.display_name,
      'about', p.about,
      'home_city_id', p.home_city_id,
      'neighborhood', p.neighborhood,
      'home_country', p.home_country,
      'pronouns', p.pronouns,
      'show_countries_played', p.show_countries_played,
      'locale', p.locale,
      'sports', sports,
      'languages', languages,
      'countries_played', countries),
    'photos', photos,
    'participation', jsonb_build_object(
      'ready', ap.account_state = 'active' and cardinality(participation_missing) = 0,
      'missing', to_jsonb(participation_missing),
      'photo_review_pending', has_pending_photo and not has_approved_photo),
    'suggested_display_name', case when p.display_name is null then ap.provider_name end
  );
end;
$$;

-- GET /v1/me
create function public.api_me()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  me jsonb;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required');
  end if;
  me := public.me_json(uid);
  if me is null then
    -- The auth trigger normally creates these rows; recover if it did not run.
    insert into public.account_private (user_id) values (uid) on conflict do nothing;
    insert into public.profiles (id) values (uid) on conflict do nothing;
    me := public.me_json(uid);
  end if;
  return jsonb_build_object('data', me);
end;
$$;

-- PATCH /v1/me/onboarding
-- Age gate (sent together): date_of_birth, confirm_adult, accepted_terms_version,
--   accepted_privacy_version, acknowledged_guidelines_version.
-- Later consent updates: the three version fields only.
-- Profile: display_name, home_city_id, sports, languages; optional about, neighborhood,
--   home_country, pronouns, countries_played, show_countries_played, locale, skip_steps.
create function public.api_me_update_onboarding(payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  allowed_keys constant text[] := array[
    'date_of_birth', 'confirm_adult', 'accepted_terms_version', 'accepted_privacy_version',
    'acknowledged_guidelines_version', 'display_name', 'home_city_id', 'sports', 'languages',
    'about', 'neighborhood', 'home_country', 'pronouns', 'countries_played',
    'show_countries_played', 'locale', 'skip_steps'];
  profile_keys constant text[] := array[
    'display_name', 'home_city_id', 'sports', 'languages', 'about', 'neighborhood', 'home_country',
    'pronouns', 'countries_played', 'show_countries_played', 'locale', 'skip_steps'];
  consent_keys constant text[] := array[
    'accepted_terms_version', 'accepted_privacy_version', 'acknowledged_guidelines_version'];
  ap public.account_private;
  errors jsonb := '{}';
  k text;
  v jsonb;
  dob date;
  age_verified boolean;
  is_age_submission boolean;
  has_consent boolean;
  new_display_name text;
  sports text[];
  languages text[];
  countries text[];
  skip text[];
  item text;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required');
  end if;
  if payload is null or jsonb_typeof(payload) <> 'object' or payload = '{}' then
    return public.api_error(400, 'VALIDATION', 'Body must be a non-empty JSON object');
  end if;

  for k in select jsonb_object_keys(payload) loop
    if not (k = any (allowed_keys)) then
      errors := errors || jsonb_build_object(k, 'unknown_field');
    end if;
  end loop;
  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Unknown fields', errors);
  end if;

  select * into ap from public.account_private where user_id = uid for update;
  if ap.user_id is null then
    insert into public.account_private (user_id) values (uid) on conflict do nothing;
    insert into public.profiles (id) values (uid) on conflict do nothing;
    select * into ap from public.account_private where user_id = uid for update;
  end if;

  case ap.account_state
    when 'age_rejected' then
      return public.api_error(403, 'AGE_REQUIREMENT_NOT_MET', 'SportHop is for adults 18+');
    when 'suspended' then
      return public.api_error(403, 'ACCOUNT_SUSPENDED', 'Account suspended');
    when 'deletion_requested' then
      return public.api_error(403, 'ACCOUNT_DELETION_PENDING', 'Account deletion requested');
    else null;
  end case;

  age_verified := ap.date_of_birth is not null and ap.adult_confirmed_at is not null;
  is_age_submission := payload ? 'date_of_birth' or payload ? 'confirm_adult';
  has_consent := payload ?| consent_keys;

  -- Age gate ------------------------------------------------------------------
  if is_age_submission and age_verified then
    return public.api_error(409, 'AGE_ALREADY_VERIFIED', 'Date of birth cannot be changed');
  end if;
  if not age_verified and not is_age_submission then
    return public.api_error(409, 'AGE_GATE_REQUIRED', 'Complete the age check first');
  end if;
  if is_age_submission and payload ?| profile_keys then
    return public.api_error(400, 'VALIDATION', 'Send the age check on its own');
  end if;

  if is_age_submission then
    v := payload -> 'date_of_birth';
    if v is null or jsonb_typeof(v) <> 'string' or (v #>> '{}') !~ '^\d{4}-\d{2}-\d{2}$' then
      errors := errors || '{"date_of_birth": "invalid"}';
    else
      begin
        dob := (v #>> '{}')::date;
        if dob > current_date or dob < date '1900-01-01' then
          errors := errors || '{"date_of_birth": "invalid"}';
        end if;
      exception when others then
        errors := errors || '{"date_of_birth": "invalid"}';
      end;
    end if;
    if payload -> 'confirm_adult' is distinct from 'true'::jsonb then
      errors := errors || '{"confirm_adult": "required"}';
    end if;
    foreach k in array consent_keys loop
      if not payload ? k then
        errors := errors || jsonb_build_object(k, 'required');
      end if;
    end loop;
  end if;

  -- Consent versions must be the current ones ---------------------------------
  if has_consent then
    if not payload ?& consent_keys then
      foreach k in array consent_keys loop
        if not payload ? k then errors := errors || jsonb_build_object(k, 'required'); end if;
      end loop;
    end if;
    if payload ? 'accepted_terms_version'
      and payload ->> 'accepted_terms_version' is distinct from public.current_legal_version('terms') then
      errors := errors || '{"accepted_terms_version": "outdated_version"}';
    end if;
    if payload ? 'accepted_privacy_version'
      and payload ->> 'accepted_privacy_version' is distinct from public.current_legal_version('privacy') then
      errors := errors || '{"accepted_privacy_version": "outdated_version"}';
    end if;
    if payload ? 'acknowledged_guidelines_version'
      and payload ->> 'acknowledged_guidelines_version' is distinct from public.current_legal_version('guidelines') then
      errors := errors || '{"acknowledged_guidelines_version": "outdated_version"}';
    end if;
  end if;

  -- Profile fields --------------------------------------------------------------
  if payload ? 'display_name' then
    v := payload -> 'display_name';
    if jsonb_typeof(v) <> 'string' then
      errors := errors || '{"display_name": "invalid"}';
    else
      new_display_name := regexp_replace(btrim(v #>> '{}'), '\s+', ' ', 'g');
      if new_display_name ~ '[[:cntrl:]]' then
        errors := errors || '{"display_name": "invalid"}';
      elsif char_length(new_display_name) < 2 then
        errors := errors || '{"display_name": "too_short"}';
      elsif char_length(new_display_name) > 40 then
        errors := errors || '{"display_name": "too_long"}';
      end if;
    end if;
  end if;

  if payload ? 'home_city_id' then
    v := payload -> 'home_city_id';
    if jsonb_typeof(v) <> 'string'
      or not exists (select 1 from public.cities where id = v #>> '{}' and is_active) then
      errors := errors || '{"home_city_id": "invalid"}';
    end if;
  end if;

  if payload ? 'sports' then
    v := payload -> 'sports';
    if jsonb_typeof(v) <> 'array' or exists (
        select 1 from jsonb_array_elements(v) e where jsonb_typeof(e) <> 'string') then
      errors := errors || '{"sports": "invalid"}';
    else
      select coalesce(array_agg(distinct e), '{}') into sports from jsonb_array_elements_text(v) e;
      if cardinality(sports) = 0 then
        errors := errors || '{"sports": "required"}';
      elsif cardinality(sports) > 8 then
        errors := errors || '{"sports": "too_many"}';
      elsif exists (select 1 from unnest(sports) s
          where not exists (select 1 from public.sports where id = s and is_active)) then
        errors := errors || '{"sports": "invalid"}';
      end if;
    end if;
  end if;

  if payload ? 'languages' then
    v := payload -> 'languages';
    if jsonb_typeof(v) <> 'array' or exists (
        select 1 from jsonb_array_elements(v) e
        where jsonb_typeof(e) <> 'string' or (e #>> '{}') !~ '^[a-z]{2,3}$') then
      errors := errors || '{"languages": "invalid"}';
    else
      select coalesce(array_agg(distinct e), '{}') into languages from jsonb_array_elements_text(v) e;
      if cardinality(languages) = 0 then
        errors := errors || '{"languages": "required"}';
      elsif cardinality(languages) > 10 then
        errors := errors || '{"languages": "too_many"}';
      end if;
    end if;
  end if;

  if payload ? 'countries_played' then
    v := payload -> 'countries_played';
    if jsonb_typeof(v) <> 'array' or exists (
        select 1 from jsonb_array_elements(v) e
        where jsonb_typeof(e) <> 'string' or (e #>> '{}') !~ '^[A-Z]{2}$') then
      errors := errors || '{"countries_played": "invalid"}';
    else
      select coalesce(array_agg(distinct e), '{}') into countries from jsonb_array_elements_text(v) e;
      if cardinality(countries) > 50 then
        errors := errors || '{"countries_played": "too_many"}';
      end if;
    end if;
  end if;

  if payload ? 'about' then
    v := payload -> 'about';
    if jsonb_typeof(v) <> 'string' then
      errors := errors || '{"about": "invalid"}';
    elsif char_length(btrim(v #>> '{}')) > 500 then
      errors := errors || '{"about": "too_long"}';
    end if;
  end if;

  if payload ? 'neighborhood' then
    v := payload -> 'neighborhood';
    if jsonb_typeof(v) not in ('string', 'null') then
      errors := errors || '{"neighborhood": "invalid"}';
    elsif char_length(btrim(v #>> '{}')) > 60 then
      errors := errors || '{"neighborhood": "too_long"}';
    end if;
  end if;

  if payload ? 'pronouns' then
    v := payload -> 'pronouns';
    if jsonb_typeof(v) not in ('string', 'null') then
      errors := errors || '{"pronouns": "invalid"}';
    elsif char_length(btrim(v #>> '{}')) > 30 then
      errors := errors || '{"pronouns": "too_long"}';
    end if;
  end if;

  if payload ? 'home_country' then
    v := payload -> 'home_country';
    if not (jsonb_typeof(v) = 'null' or (jsonb_typeof(v) = 'string' and (v #>> '{}') ~ '^[A-Z]{2}$')) then
      errors := errors || '{"home_country": "invalid"}';
    end if;
  end if;

  if payload ? 'show_countries_played' and jsonb_typeof(payload -> 'show_countries_played') <> 'boolean' then
    errors := errors || '{"show_countries_played": "invalid"}';
  end if;

  if payload ? 'locale' and (payload ->> 'locale') is distinct from 'en'
    and (payload ->> 'locale') is distinct from 'ru' then
    errors := errors || '{"locale": "invalid"}';
  end if;

  if payload ? 'skip_steps' then
    v := payload -> 'skip_steps';
    if jsonb_typeof(v) <> 'array' or exists (
        select 1 from jsonb_array_elements(v) e
        where jsonb_typeof(e) <> 'string' or (e #>> '{}') not in ('photos', 'about', 'countries_played')) then
      errors := errors || '{"skip_steps": "invalid"}';
    else
      select coalesce(array_agg(distinct e), '{}') into skip from jsonb_array_elements_text(v) e;
    end if;
  end if;

  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Some fields are invalid', errors);
  end if;

  -- Writes ------------------------------------------------------------------------
  if is_age_submission then
    if dob > (current_date - interval '18 years')::date then
      -- Do not keep the DOB of a minor; the account can never be activated.
      update public.account_private
      set account_state = 'age_rejected', updated_at = now()
      where user_id = uid;
      return public.api_error(403, 'AGE_REQUIREMENT_NOT_MET', 'SportHop is for adults 18+');
    end if;
    update public.account_private
    set date_of_birth = dob, adult_confirmed_at = now(), updated_at = now()
    where user_id = uid;
    update public.profiles set onboarding_state = 'profile', updated_at = now()
    where id = uid and onboarding_state = 'age_gate';
  end if;

  if has_consent then
    update public.account_private
    set terms_version = payload ->> 'accepted_terms_version', terms_accepted_at = now(),
        privacy_version = payload ->> 'accepted_privacy_version', privacy_accepted_at = now(),
        guidelines_version = payload ->> 'acknowledged_guidelines_version', guidelines_shown_at = now(),
        updated_at = now()
    where user_id = uid;
  end if;

  update public.profiles set
    display_name = case when payload ? 'display_name' then new_display_name else display_name end,
    home_city_id = case when payload ? 'home_city_id' then payload ->> 'home_city_id' else home_city_id end,
    about = case when payload ? 'about' then btrim(payload ->> 'about') else about end,
    neighborhood = case when payload ? 'neighborhood' then nullif(btrim(payload ->> 'neighborhood'), '') else neighborhood end,
    pronouns = case when payload ? 'pronouns' then nullif(btrim(payload ->> 'pronouns'), '') else pronouns end,
    home_country = case when payload ? 'home_country' then payload ->> 'home_country' else home_country end,
    show_countries_played = case when payload ? 'show_countries_played'
      then (payload ->> 'show_countries_played')::boolean else show_countries_played end,
    locale = case when payload ? 'locale' then payload ->> 'locale' else locale end,
    updated_at = now()
  where id = uid and payload ?| profile_keys;

  if sports is not null then
    delete from public.profile_sports where user_id = uid and not (sport_id = any (sports));
    insert into public.profile_sports (user_id, sport_id)
      select uid, s from unnest(sports) s on conflict do nothing;
  end if;
  if languages is not null then
    delete from public.profile_languages where user_id = uid and not (language_code = any (languages));
    insert into public.profile_languages (user_id, language_code)
      select uid, l from unnest(languages) l on conflict do nothing;
  end if;
  if countries is not null then
    delete from public.profile_countries_played where user_id = uid and not (country_code = any (countries));
    insert into public.profile_countries_played (user_id, country_code)
      select uid, c from unnest(countries) c on conflict do nothing;
  end if;
  if skip is not null then
    update public.account_private
    set skipped_steps = array(select distinct unnest(skipped_steps || skip)), updated_at = now()
    where user_id = uid;
  end if;

  -- Activate once the age gate and every mandatory profile field are done.
  update public.profiles p set onboarding_state = 'complete', updated_at = now()
  where p.id = uid and p.onboarding_state = 'profile'
    and p.display_name is not null and p.home_city_id is not null
    and exists (select 1 from public.profile_sports where user_id = uid)
    and exists (select 1 from public.profile_languages where user_id = uid);
  update public.account_private a set account_state = 'active', updated_at = now()
  where a.user_id = uid and a.account_state = 'pending'
    and a.terms_version is not null and a.privacy_version is not null and a.guidelines_version is not null
    and exists (select 1 from public.profiles p where p.id = uid and p.onboarding_state = 'complete');

  return jsonb_build_object('data', public.me_json(uid));
end;
$$;

-- DELETE /v1/me/devices/:installation_id — called on sign-out so this installation
-- stops receiving the account's pushes. Idempotent.
create function public.api_me_unregister_device(p_installation_id text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required');
  end if;
  delete from public.device_tokens where installation_id = p_installation_id and owner_id = uid;
  return jsonb_build_object('data', jsonb_build_object('installation_id', p_installation_id));
end;
$$;

-- POST /v1/analytics/events (guest or signed in). Up to 20 allowlisted events per call.
create function public.api_record_analytics(events jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  allowed_keys constant text[] := array[
    'event_name', 'city_id', 'sport_id', 'event_id', 'app_version', 'platform', 'timestamp'];
  e jsonb;
  inserted integer := 0;
begin
  if jsonb_typeof(events) <> 'array' or jsonb_array_length(events) > 20 then
    return public.api_error(400, 'VALIDATION', 'events must be an array of at most 20 items');
  end if;
  for e in select * from jsonb_array_elements(events) loop
    -- Events with unexpected properties are dropped, not stored.
    if jsonb_typeof(e) <> 'object'
      or exists (select 1 from jsonb_object_keys(e) k where not (k = any (allowed_keys))) then
      continue;
    end if;
    begin
      insert into public.analytics_events
        (event_name, account_id, city_id, sport_id, event_id, app_version, platform, client_timestamp)
      values (e ->> 'event_name', auth.uid(), e ->> 'city_id', e ->> 'sport_id',
        (e ->> 'event_id')::uuid, e ->> 'app_version', e ->> 'platform', (e ->> 'timestamp')::timestamptz);
      inserted := inserted + 1;
    exception when others then
      null; -- malformed event: drop it
    end;
  end loop;
  return jsonb_build_object('data', jsonb_build_object('accepted', inserted));
end;
$$;

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.api_config(), public.api_record_analytics(jsonb) to anon, authenticated;
grant execute on function public.api_me(), public.api_me_update_onboarding(jsonb),
  public.api_me_unregister_device(text) to authenticated;
