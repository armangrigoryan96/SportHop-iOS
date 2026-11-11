-- GET /v1/me/events?section=joined — events the caller asked to join or is going to: pending and
-- waitlisted requests before the start, accepted places until the end. SC-07 adds past events
-- and paging.
create or replace function public.api_me_events(p_section text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if p_section = 'hosting' then
    return jsonb_build_object('data', coalesce((
      select jsonb_agg(public.event_editor_json(e)
        order by e.status <> 'draft', case when e.status = 'draft' then e.updated_at end desc, e.start_at, e.id)
      from public.events e
      where e.host_id = uid and (e.status = 'draft' or (e.status = 'published' and e.end_at > now()))), '[]'));
  end if;
  if p_section = 'joined' then
    return jsonb_build_object('data', coalesce((
      select jsonb_agg(public.event_public_json(e, public.event_accepted_count(e.id))
          || jsonb_build_object('membership_status', m.status)
        order by e.start_at, e.id)
      from public.event_memberships m
      join public.events e on e.id = m.event_id
      where m.user_id = uid and m.role = 'participant' and e.status = 'published'
        and e.moderation_visibility = 'visible' and not public.blocked_between(uid, e.host_id)
        and ((m.status = 'accepted' and e.end_at > now())
          or (m.status in ('pending', 'waitlisted') and e.start_at > now()))), '[]'));
  end if;
  return public.api_error(400, 'VALIDATION', 'Unknown section', '{"section": "invalid"}');
end;
$$;
