-- Reverts 20261109120000_profile_api.sql.
begin;
drop function public.api_profile(uuid);
drop function public.api_me_update_profile(jsonb);
commit;
