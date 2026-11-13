-- Reverts 20261121120000_avatar_initials.sql: avatars go back to approved photo IDs only.
create or replace function public.event_avatars(p_event_id uuid, viewer uuid, max_count integer)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(a.photo_id order by a.host desc, a.created_at), '[]')
  from (
    select public.member_avatar(m.user_id) photo_id, m.role = 'host' host, m.created_at
    from public.event_memberships m
    where m.event_id = p_event_id and m.status = 'accepted'
      and public.member_avatar(m.user_id) is not null
      and not public.blocked_between(viewer, m.user_id)
    order by m.role = 'host' desc, m.created_at
    limit max_count) a
$$;

revoke execute on function public.event_avatars(uuid, uuid, integer) from public, anon, authenticated;
