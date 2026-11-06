-- Reverts 20261106120200_storage.sql. Run this one first. Fails if the bucket still holds files:
-- remove them through the Storage API, because deleting the rows would orphan them.
begin;
set local storage.allow_delete_query = 'true';
delete from storage.buckets where id = 'profile-photos';
commit;
