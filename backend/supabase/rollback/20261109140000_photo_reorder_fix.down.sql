-- Reverts 20261109140000_photo_reorder_fix.sql to the first version (re-run the
-- api_photos_reorder definition from 20261109130000_photos.sql after this).
begin;
alter table public.profile_photos drop constraint profile_photos_owner_id_slot_key;
alter table public.profile_photos add constraint profile_photos_owner_id_slot_key unique (owner_id, slot);
commit;
