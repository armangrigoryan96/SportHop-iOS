-- SC-03 profile API: editing your own profile and the safe view of another member.

-- PATCH /v1/me/profile — edit after onboarding. Same fields and validation as onboarding
-- (one set of rules), minus the age gate, consent and skip steps.
create function public.api_me_update_profile(payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  editable constant text[] := array[
    'display_name', 'home_city_id', 'sports', 'languages', 'about', 'neighborhood', 'home_country',
    'pronouns', 'countries_played', 'show_countries_played', 'locale'];
  errors jsonb := '{}';
  k text;
begin
  if auth.uid() is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required');
  end if;
  if payload is null or jsonb_typeof(payload) <> 'object' or payload = '{}' then
    return public.api_error(400, 'VALIDATION', 'Body must be a non-empty JSON object');
  end if;
  for k in select jsonb_object_keys(payload) loop
    if not (k = any (editable)) then
      errors := errors || jsonb_build_object(k, 'unknown_field');
    end if;
  end loop;
  if errors <> '{}' then
    return public.api_error(400, 'VALIDATION', 'Unknown fields', errors);
  end if;
  return public.api_me_update_onboarding(payload);
end;
$$;

-- GET /v1/profiles/:id — what a signed-in, active adult may see of another member.
-- Never contains email, DOB, sign-in provider, account state or payment data. Unknown,
-- unfinished, inactive and blocked (either direction) profiles all answer 404.
create function public.api_profile(p_profile_id uuid)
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
    or exists (select 1 from public.blocks
      where (blocker_id = uid and blocked_id = p.id) or (blocker_id = p.id and blocked_id = uid)) then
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

revoke execute on function public.api_me_update_profile(jsonb), public.api_profile(uuid)
  from public, anon, authenticated;
grant execute on function public.api_me_update_profile(jsonb), public.api_profile(uuid) to authenticated;
