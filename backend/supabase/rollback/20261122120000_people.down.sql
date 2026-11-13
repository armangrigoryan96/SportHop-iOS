-- Reverts 20261122120000_people.sql: no People list, invites, skill levels or rate counters.
drop function public.api_event_invite(uuid, uuid);
drop function public.api_city_people(text, text, text, text, text);
drop function public.api_me_update_people(jsonb);

drop function public.api_me_update_profile(jsonb);
alter function public.api_me_update_profile_base(jsonb) rename to api_me_update_profile;
grant execute on function public.api_me_update_profile(jsonb) to authenticated;

drop function public.me_json(uuid);
alter function public.me_json_base(uuid) rename to me_json;

-- api_profile without skill_levels.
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
    'languages', coalesce((select jsonb_agg(language_code order by language_code)
      from public.profile_languages where user_id = p.id), '[]'),
    'countries_played', case when p.show_countries_played then coalesce((
      select jsonb_agg(country_code order by country_code)
      from public.profile_countries_played where user_id = p.id), '[]') else '[]' end,
    'photos', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'slot', slot) order by slot)
      from public.profile_photos where owner_id = p.id and review_status = 'approved'), '[]'),
    'is_self', p.id = uid
  ));
end;
$$;

drop function public.skill_levels_json(uuid);
drop function public.rate_allow(uuid, text, integer, interval);
drop table public.rate_hits;

drop index public.profiles_people;
alter table public.profiles
  drop column people_listed_at,
  drop column people_until,
  drop column people_from,
  drop column people_city_id,
  drop column people_visible;
alter table public.profile_sports drop column skill_level;
