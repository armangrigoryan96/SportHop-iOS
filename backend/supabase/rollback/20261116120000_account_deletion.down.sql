-- Reverts 20261116120000_account_deletion.sql. Accounts already deleted stay deleted; events moved to
-- the "Deleted member" host keep it, so the placeholder user is only removed when it hosts nothing.
drop function if exists public.account_deletion_finish(uuid, text);
drop function if exists public.account_deletion_purge(uuid);
drop function if exists public.account_deletion_prepare(uuid);
drop function if exists public.account_deletion_request(uuid);
delete from auth.users u where u.id = public.deleted_member_id()
  and not exists (select 1 from public.events e where e.host_id = u.id);
drop function if exists public.deleted_member_id();
