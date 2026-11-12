-- SC-10 moderator site polish after the first check on Dev: the decision log names its targets
-- (member name or event title), and an attendance correction names the member instead of an ID.

create or replace function public.admin_actions_json(p_target_id uuid, p_report_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'report_id', a.report_id, 'action', a.action,
      'target_type', a.target_type, 'target_id', a.target_id, 'reason', a.reason, 'created_at', a.created_at,
      'target_label', case a.target_type
        when 'user' then (select display_name from public.profiles where id = a.target_id)
        when 'event' then (select title from public.events where id = a.target_id) end,
      'moderator', jsonb_build_object('id', a.moderator_id, 'display_name', p.display_name))
    order by a.created_at desc, a.id), '[]')
  from (select * from public.moderation_actions x
        where (p_target_id is null or x.target_id = p_target_id) and (p_report_id is null or x.report_id = p_report_id)
        order by x.created_at desc limit 200) a
  left join public.profiles p on p.id = a.moderator_id
$$;

-- PATCH /v1/admin/events/:id/attendance {user_id, attendance, reason, report_id?}. A correction
-- after a dispute; unlike the host, moderators are not limited to the 7-day window.
create or replace function public.api_admin_attendance(p_event_id uuid, p_user_id uuid, p_attendance text,
  p_report_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  e public.events;
  m public.event_memberships;
  bad jsonb := public.admin_input_error(p_report_id, p_reason);
begin
  if uid is null then return public.admin_denied(); end if;
  if bad is not null then return bad; end if;
  if p_attendance is null or not (p_attendance = any (enum_range(null::public.attendance_status)::text[])) then
    return public.api_error(400, 'VALIDATION', 'Unknown attendance', '{"attendance": "invalid"}');
  end if;
  select * into e from public.events where id = p_event_id and status <> 'draft' for update;
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if e.status = 'cancelled' then return public.api_error(409, 'EVENT_CANCELLED', 'This event was cancelled'); end if;
  if e.end_at > now() then return public.api_error(409, 'EVENT_NOT_ENDED', 'The event has not ended yet'); end if;
  select * into m from public.event_memberships
  where event_id = e.id and user_id = p_user_id and role = 'participant' and status = 'accepted' for update;
  if m.id is null then return public.api_error(404, 'NOT_FOUND', 'Member not found'); end if;
  if m.attendance <> p_attendance::public.attendance_status then
    update public.event_memberships set attendance = p_attendance::public.attendance_status
    where id = m.id returning * into m;
    perform public.admin_record(uid, p_report_id, 'attendance_' || p_attendance, 'event', e.id,
      left(btrim(p_reason) || ' — ' || coalesce((select display_name from public.profiles where id = p_user_id),
        p_user_id::text), 1000));
  end if;
  return jsonb_build_object('data', jsonb_build_object('user_id', m.user_id, 'attendance', m.attendance));
end;
$$;
