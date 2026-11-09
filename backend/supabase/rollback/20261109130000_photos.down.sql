-- Reverts 20261109130000_photos.sql.
begin;
drop function public.api_photo_access(uuid);
drop function public.api_photo_delete(uuid);
drop function public.api_photos_reorder(jsonb);
drop function public.photo_discard_upload(uuid, uuid);
drop function public.photo_commit_upload(uuid, uuid);
drop function public.api_photo_upload_key(uuid);
drop function public.api_photo_upload_intent(integer);
drop function public.photo_owner_error(uuid);
drop table public.photo_uploads;
commit;
