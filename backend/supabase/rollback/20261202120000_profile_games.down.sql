-- Reverts 20261202120000_profile_games.sql.

drop function public.api_profile_games(uuid, text, text);
