-- SC-10 reports and blocks. A report is a private note to moderators with a snapshot of what the
-- reporter saw; it never bans anyone by itself. A block is backed by the server everywhere the
-- other member could appear (profiles, rosters, chat, requests); this file adds the commands and
-- the effects on upcoming events.

-- What the reporter saw, kept for case work only. Never returned to the reporter.
alter table public.reports add column evidence jsonb not null default '{}' check (jsonb_typeof(evidence) = 'object');
create index reports_target on public.reports (target_type, target_id);

create function public.report_json(r public.reports)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_build_object('id', r.id, 'target_type', r.target_type, 'target_id', r.target_id,
    'reason', r.reason, 'state', r.state, 'created_at', r.created_at, 'updated_at', r.updated_at)
$$;

-- POST /v1/reports {target_type, target_id, reason, explanation?}. Only things the reporter can
-- see may be reported. Reporting the same thing again while the case is open returns that case.
create function public.api_report_create(p_target_type text, p_target_id uuid, p_reason text, p_explanation text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  target public.report_target;
  reason public.report_reason;
  explanation text := coalesce(btrim(p_explanation), '');
  evidence jsonb;
  r public.reports;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  if p_target_type is null or p_target_type not in ('user', 'event', 'message', 'photo') then
    return public.api_error(400, 'VALIDATION', 'Unknown target', '{"target_type": "invalid"}');
  end if;
  if p_reason is null or p_reason not in (
      'spam', 'harassment', 'inappropriate_content', 'misleading_event', 'payment_dispute', 'other') then
    return public.api_error(400, 'VALIDATION', 'Choose a reason', '{"reason": "invalid"}');
  end if;
  if char_length(explanation) > 1000 then
    return public.api_error(400, 'VALIDATION', 'Explanation is up to 1000 characters', '{"explanation": "length"}');
  end if;
  target := p_target_type::public.report_target;
  reason := p_reason::public.report_reason;

  if target = 'user' then
    select jsonb_build_object('display_name', p.display_name, 'about', p.about,
        'photo_ids', coalesce((select jsonb_agg(ph.id order by ph.slot) from public.profile_photos ph
          where ph.owner_id = p.id and ph.review_status = 'approved'), '[]'))
      into evidence
    from public.profiles p where p.id = p_target_id and p.id <> uid and p.onboarding_state = 'complete';
  elsif target = 'event' then
    select jsonb_build_object('host_id', e.host_id, 'title', e.title, 'description', e.description,
        'start_at', e.start_at, 'status', e.status)
      into evidence
    from public.events e where e.id = p_target_id and e.host_id <> uid and e.status <> 'draft';
  elsif target = 'message' then
    select jsonb_build_object('event_id', m.event_id, 'author_id', m.author_id, 'body', m.body,
        'created_at', m.created_at)
      into evidence
    from public.messages m
    where m.id = p_target_id and m.kind = 'user' and m.removed_at is null and m.author_id <> uid
      and public.actor_can_read_event_private(m.event_id, uid);
  else
    select jsonb_build_object('owner_id', ph.owner_id, 'slot', ph.slot, 'storage_key', ph.storage_key)
      into evidence
    from public.profile_photos ph where ph.id = p_target_id and ph.owner_id <> uid and ph.review_status = 'approved';
  end if;
  if evidence is null then return public.api_error(404, 'NOT_FOUND', 'Nothing to report'); end if;

  select * into r from public.reports
  where reporter_id = uid and target_type = target and target_id = p_target_id and state <> 'closed'
  order by created_at desc limit 1;
  if r.id is not null then return jsonb_build_object('data', public.report_json(r)); end if;
  if (select count(*) from public.reports where reporter_id = uid and created_at > now() - interval '1 hour') >= 5 then
    return public.api_error(429, 'RATE_LIMITED', 'You can send up to 5 reports an hour');
  end if;

  insert into public.reports (reporter_id, target_type, target_id, reason, explanation, evidence)
  values (uid, target, p_target_id, reason, explanation, evidence)
  returning * into r;
  insert into public.audit_logs (actor_id, action, target_type, target_id)
  values (uid, 'report.create', 'report', r.id);
  return jsonb_build_object('data', public.report_json(r));
end;
$$;

-- GET /v1/me/reports — the member's own reports and their status, newest first.
create function public.api_me_reports()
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
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(public.report_json(r) order by r.created_at desc, r.id)
    from (select * from public.reports where reporter_id = uid order by created_at desc limit 100) r), '[]'));
end;
$$;

-- POST /v1/me/blocks/:user_id. A host who blocks a participant removes them from the host's
-- upcoming events; a member who blocks a host leaves that host's upcoming events (the app asks
-- first). Neither side is notified. Two ordinary participants of one event both stay in it.
create function public.api_block(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  e public.events;
  m public.event_memberships;
  was public.membership_status;
  left_events integer := 0;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  if p_user_id = uid or not exists (select 1 from public.profiles where id = p_user_id) then
    return public.api_error(404, 'NOT_FOUND', 'Member not found');
  end if;
  insert into public.blocks (blocker_id, blocked_id) values (uid, p_user_id) on conflict do nothing;

  -- Lock events in id order, the same way every command locks one event.
  for e in
    select ev.* from public.events ev
    where ev.status = 'published' and ev.start_at > now()
      and ((ev.host_id = uid and exists (select 1 from public.event_memberships x
              where x.event_id = ev.id and x.user_id = p_user_id and x.status in ('pending', 'waitlisted', 'accepted')))
        or (ev.host_id = p_user_id and exists (select 1 from public.event_memberships x
              where x.event_id = ev.id and x.user_id = uid and x.status in ('pending', 'waitlisted', 'accepted'))))
    order by ev.id
    for update
  loop
    select * into m from public.event_memberships
    where event_id = e.id and user_id = case when e.host_id = uid then p_user_id else uid end
      and role = 'participant' and status in ('pending', 'waitlisted', 'accepted')
    for update;
    continue when m.id is null;
    was := m.status;
    if e.host_id = uid then
      update public.event_memberships set status = 'removed', decided_at = now(), removal_reason = 'blocked'
      where id = m.id returning * into m;
    else
      update public.event_memberships set status = 'left', decided_at = now()
      where id = m.id returning * into m;
      left_events := left_events + 1;
    end if;
    if was = 'accepted' then perform public.event_place_opened(e, m); end if;
  end loop;

  insert into public.audit_logs (actor_id, action, target_type, target_id)
  values (uid, 'block.create', 'user', p_user_id);
  return jsonb_build_object('data', jsonb_build_object('user_id', p_user_id, 'blocked', true, 'left_events', left_events));
end;
$$;

-- DELETE /v1/me/blocks/:user_id. Past removals stay; the member may request again.
create function public.api_unblock(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  if not public.actor_is_active(uid) then
    return public.api_error(403, 'ACCOUNT_NOT_ACTIVE', 'Account is not active');
  end if;
  delete from public.blocks where blocker_id = uid and blocked_id = p_user_id;
  return jsonb_build_object('data', jsonb_build_object('user_id', p_user_id, 'blocked', false));
end;
$$;

-- GET /v1/me/blocks — the settings list. Names stay visible here so the member can unblock.
create function public.api_me_blocks()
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
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(jsonb_build_object('user_id', b.blocked_id, 'display_name', p.display_name,
        'blocked_at', b.created_at) order by b.created_at desc, b.blocked_id)
    from public.blocks b join public.profiles p on p.id = b.blocked_id
    where b.blocker_id = uid), '[]'));
end;
$$;

-- Same as before, plus viewer.blocked_member_present: a member the viewer blocked (or who blocked
-- them) is accepted in this event. Their profile and messages stay hidden; nobody is removed.
create or replace function public.api_event_detail(p_event_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  member boolean := uid is not null and public.actor_is_active(uid);
  e public.events;
  host public.profiles;
  ms public.event_memberships;
  ep public.event_private;
  pr public.payment_records;
  accepted integer;
  is_host boolean;
  can_private boolean := false;
begin
  select * into e from public.events where id = p_event_id;
  if e.id is null
    or (e.status = 'draft' and e.host_id is distinct from uid)
    or (e.moderation_visibility <> 'visible' and e.host_id is distinct from uid)
    or public.blocked_between(uid, e.host_id) then
    return public.api_error(404, 'NOT_FOUND', 'Event not found');
  end if;
  is_host := e.host_id = uid;
  select * into host from public.profiles where id = e.host_id;
  accepted := public.event_accepted_count(e.id);
  if uid is not null then
    select * into ms from public.event_memberships where event_id = e.id and user_id = uid;
  end if;
  if e.status <> 'draft' and public.actor_can_read_event_private(e.id, uid) then
    can_private := true;
    select * into ep from public.event_private where event_id = e.id;
  end if;
  if member and public.payment_visible_to_self(e.id, uid) then
    select * into pr from public.payment_records where event_id = e.id and participant_id = uid;
  end if;

  return jsonb_build_object('data', public.event_public_json(e, accepted) || jsonb_build_object(
    'description', e.description, 'equipment_notes', e.equipment_notes,
    'cancellation_note', e.cancellation_note, 'cancelled_at', e.cancelled_at,
    'cancel_reason', e.cancel_reason, 'version', e.version,
    -- Guests see the host's first name only.
    'host', case when member then jsonb_build_object(
        'id', host.id, 'display_name', host.display_name, 'photo_id', public.member_avatar(host.id))
      else jsonb_build_object('first_name', split_part(host.display_name, ' ', 1)) end,
    'roster', case when member then coalesce((
        select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'display_name', p.display_name,
          'photo_id', public.member_avatar(m.user_id), 'role', m.role)
          || case when is_host and m.role = 'participant' then jsonb_build_object('attendance', m.attendance)
             else '{}' end
          order by m.role, m.created_at)
        from public.event_memberships m
        join public.profiles p on p.id = m.user_id
        where m.event_id = e.id and m.status = 'accepted' and not public.blocked_between(uid, m.user_id)),
      '[]') end,
    'private', case when can_private then jsonb_build_object(
        'payment_instructions', coalesce(ep.payment_instructions, ''),
        'external_group_type', ep.external_group_type, 'external_group_url', ep.external_group_url) end,
    'viewer', jsonb_build_object(
      'action', public.event_viewer_action(e, uid, accepted),
      'membership_status', case when ms.id is not null then public.membership_effective_status(ms, e) end,
      'payment_status', pr.status,
      'request_count', case when is_host then public.event_open_request_count(e) end,
      'attendance_open', case when is_host then public.attendance_open(e) end,
      'attendance', case when member and ms.role = 'participant' and ms.status = 'accepted'
        and ms.attendance <> 'unknown' then ms.attendance end,
      'feedback', case when member then public.feedback_state(e, ms) end,
      'blocked_member_present', case when member then exists (
        select 1 from public.event_memberships m
        where m.event_id = e.id and m.status = 'accepted' and m.user_id <> uid
          and public.blocked_between(uid, m.user_id)) end)));
end;
$$;

revoke execute on function public.report_json(public.reports),
  public.api_report_create(text, uuid, text, text), public.api_me_reports(),
  public.api_block(uuid), public.api_unblock(uuid), public.api_me_blocks()
  from public, anon, authenticated;
grant execute on function public.api_report_create(text, uuid, text, text), public.api_me_reports(),
  public.api_block(uuid), public.api_unblock(uuid), public.api_me_blocks()
  to authenticated;
