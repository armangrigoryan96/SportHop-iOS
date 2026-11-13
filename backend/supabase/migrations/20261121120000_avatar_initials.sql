-- Ticket 13: each avatar in the preview stack carries the member's first initial, so the app can
-- draw a letter while the photo loads, when it fails, or when the member has no approved photo.
-- Members without a photo are now included too (as initials). Still members only, blocked people
-- left out; guests keep getting counts only.

create or replace function public.event_avatars(p_event_id uuid, viewer uuid, max_count integer)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object('photo_id', a.photo_id, 'initial', a.initial)
    order by a.host desc, a.created_at), '[]')
  from (
    select public.member_avatar(m.user_id) photo_id,
      nullif(upper(left(btrim(p.display_name), 1)), '') initial,
      m.role = 'host' host, m.created_at
    from public.event_memberships m
    left join public.profiles p on p.id = m.user_id
    where m.event_id = p_event_id and m.status = 'accepted'
      and not public.blocked_between(viewer, m.user_id)
    order by m.role = 'host' desc, m.created_at
    limit max_count) a
$$;

revoke execute on function public.event_avatars(uuid, uuid, integer) from public, anon, authenticated;
