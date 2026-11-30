-- Reverts 20261124120000_photo_optional.sql: joining, hosting and People need a photo again.

create or replace function public.me_json_base(uid uuid)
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
  -- A photo waiting for review is enough to take part (others see it once approved); a rejected
  -- one is not. The key keeps its name for the apps.
  if not (has_approved_photo or has_pending_photo) then
    participation_missing := array_append(participation_missing, 'approved_photo');
  end if;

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
