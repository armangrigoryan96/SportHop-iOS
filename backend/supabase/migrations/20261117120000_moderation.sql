-- SC-10 moderator tools, used by the admin web site through /v1/admin/... Only staff (staff_roles,
-- granted by operators) with an active account and a second factor (aal2) get in. Every decision
-- is a moderation_actions row (who, what, why, when) plus an audit_logs row; reading a case,
-- a member or an event is audited too. Evidence is shown only inside a case.

create function public.admin_actor()
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select auth.uid()
  where public.actor_is_moderator(auth.uid()) and coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
$$;

create function public.admin_denied()
returns jsonb
language sql
stable
set search_path = ''
as $$ select public.api_error(403, 'FORBIDDEN', 'Moderators only (with two-factor sign-in)') $$;

-- Checks the optional report and the reason every decision needs. Null when both are fine.
create function public.admin_input_error(p_report_id uuid, p_reason text)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when p_report_id is not null and not exists (select 1 from public.reports where id = p_report_id)
      then public.api_error(404, 'NOT_FOUND', 'Report not found')
    when coalesce(char_length(btrim(p_reason)), 0) not between 1 and 1000
      then public.api_error(400, 'VALIDATION', 'Give a reason (up to 1000 characters)', '{"reason": "length"}')
  end
$$;

create function public.admin_record(p_mod uuid, p_report_id uuid, p_action text,
  p_target public.report_target, p_target_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.moderation_actions (report_id, moderator_id, action, target_type, target_id, reason)
  values (p_report_id, p_mod, p_action, p_target, p_target_id, coalesce(btrim(p_reason), ''));
  insert into public.audit_logs (actor_id, action, target_type, target_id)
  values (p_mod, 'admin.' || p_action, p_target::text, p_target_id);
  if p_report_id is not null then
    update public.reports set state = 'in_review', updated_at = now() where id = p_report_id and state = 'open';
  end if;
end;
$$;

create function public.admin_read(p_mod uuid, p_target text, p_target_id uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.audit_logs (actor_id, action, target_type, target_id)
  values (p_mod, 'admin.read', p_target, p_target_id)
$$;

create function public.admin_actions_json(p_target_id uuid, p_report_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'report_id', a.report_id, 'action', a.action,
      'target_type', a.target_type, 'target_id', a.target_id, 'reason', a.reason, 'created_at', a.created_at,
      'moderator', jsonb_build_object('id', a.moderator_id, 'display_name', p.display_name))
    order by a.created_at desc, a.id), '[]')
  from (select * from public.moderation_actions x
        where (p_target_id is null or x.target_id = p_target_id) and (p_report_id is null or x.report_id = p_report_id)
        order by x.created_at desc limit 200) a
  left join public.profiles p on p.id = a.moderator_id
$$;

-- Harassment and inappropriate content are the urgent safety queue: they come first.
create function public.admin_report_row(r public.reports)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select public.report_json(r) || jsonb_build_object(
    'urgent', r.reason in ('harassment', 'inappropriate_content'),
    'explanation', r.explanation,
    'label', case r.target_type
      when 'user' then r.evidence ->> 'display_name'
      when 'event' then r.evidence ->> 'title'
      when 'message' then left(r.evidence ->> 'body', 80)
      else 'Photo' end,
    'reporter', jsonb_build_object('id', r.reporter_id,
      'display_name', (select display_name from public.profiles where id = r.reporter_id)),
    'open_reports_on_target', (select count(*) from public.reports x
      where x.target_type = r.target_type and x.target_id = r.target_id and x.state <> 'closed'))
$$;

-- GET /v1/admin/me — who is signed in to the site, and the queue size.
create function public.api_admin_me()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
begin
  if uid is null then return public.admin_denied(); end if;
  return jsonb_build_object('data', jsonb_build_object(
    'user_id', uid,
    'role', (select role from public.staff_roles where user_id = uid),
    'display_name', (select display_name from public.profiles where id = uid),
    'open_reports', (select count(*) from public.reports where state <> 'closed')));
end;
$$;

-- GET /v1/admin/reports?state=active|open|in_review|closed. Active cases: urgent first, then oldest.
create function public.api_admin_reports(p_state text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  wanted text := coalesce(p_state, 'active');
begin
  if uid is null then return public.admin_denied(); end if;
  if wanted not in ('active', 'open', 'in_review', 'closed') then
    return public.api_error(400, 'VALIDATION', 'Unknown state', '{"state": "invalid"}');
  end if;
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(public.admin_report_row(r) order by
      case when wanted = 'closed' then 0 when r.reason in ('harassment', 'inappropriate_content') then 0 else 1 end,
      case when wanted = 'closed' then -extract(epoch from r.updated_at) else extract(epoch from r.created_at) end,
      r.id)
    from (select * from public.reports x
          where case wanted when 'active' then x.state <> 'closed' else x.state::text = wanted end
          order by case when wanted = 'closed' then x.updated_at end desc, x.created_at
          limit 200) r), '[]'));
end;
$$;

-- What the target looks like now (the evidence is what the reporter saw then).
create function public.admin_target_json(p_type public.report_target, p_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select case p_type
    when 'user' then (select jsonb_build_object('id', p.id, 'display_name', p.display_name,
        'account_state', a.account_state)
      from public.profiles p join public.account_private a on a.user_id = p.id where p.id = p_id)
    when 'event' then (select jsonb_build_object('id', e.id, 'title', e.title, 'status', e.status,
        'visibility', e.moderation_visibility, 'host_id', e.host_id, 'start_at', e.start_at, 'end_at', e.end_at)
      from public.events e where e.id = p_id)
    when 'message' then (select jsonb_build_object('id', m.id, 'event_id', m.event_id, 'author_id', m.author_id,
        'author_name', p.display_name, 'removed', m.removed_at is not null)
      from public.messages m left join public.profiles p on p.id = m.author_id where m.id = p_id)
    else (select jsonb_build_object('id', ph.id, 'owner_id', ph.owner_id, 'slot', ph.slot,
        'review_status', ph.review_status)
      from public.profile_photos ph where ph.id = p_id)
  end
$$;

-- GET /v1/admin/reports/:id — the case: evidence, the target now, other reports on it, actions.
-- Opening an open case puts it in review.
create function public.api_admin_report(p_report_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  r public.reports;
begin
  if uid is null then return public.admin_denied(); end if;
  update public.reports set state = 'in_review', updated_at = now() where id = p_report_id and state = 'open';
  select * into r from public.reports where id = p_report_id;
  if r.id is null then return public.api_error(404, 'NOT_FOUND', 'Report not found'); end if;
  perform public.admin_read(uid, 'report', r.id);
  return jsonb_build_object('data', public.admin_report_row(r) || jsonb_build_object(
    'evidence', r.evidence,
    'target', public.admin_target_json(r.target_type, r.target_id),
    'other_reports', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'reason', x.reason,
        'state', x.state, 'created_at', x.created_at) order by x.created_at desc)
      from public.reports x where x.target_type = r.target_type and x.target_id = r.target_id and x.id <> r.id), '[]'),
    'actions', public.admin_actions_json(null, r.id)));
end;
$$;

-- POST /v1/admin/reports/:id/note|close|reopen {note}. A note needs text; closing may have one.
create function public.api_admin_report_update(p_report_id uuid, p_action text, p_note text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  r public.reports;
  note text := coalesce(btrim(p_note), '');
begin
  if uid is null then return public.admin_denied(); end if;
  if p_action is null or p_action not in ('note', 'close', 'reopen') then
    return public.api_error(404, 'NOT_FOUND', 'Not found');
  end if;
  select * into r from public.reports where id = p_report_id for update;
  if r.id is null then return public.api_error(404, 'NOT_FOUND', 'Report not found'); end if;
  if char_length(note) > 1000 or (p_action = 'note' and note = '') then
    return public.api_error(400, 'VALIDATION', 'Write a note (up to 1000 characters)', '{"note": "length"}');
  end if;
  if (p_action = 'close' and r.state = 'closed') or (p_action = 'reopen' and r.state <> 'closed') then
    return jsonb_build_object('data', public.admin_report_row(r));
  end if;
  update public.reports
  set state = case p_action when 'close' then 'closed' when 'reopen' then 'in_review' else state end, updated_at = now()
  where id = r.id returning * into r;
  insert into public.moderation_actions (report_id, moderator_id, action, target_type, target_id, reason)
  values (r.id, uid, 'report_' || p_action, r.target_type, r.target_id, note);
  insert into public.audit_logs (actor_id, action, target_type, target_id)
  values (uid, 'admin.report_' || p_action, 'report', r.id);
  return jsonb_build_object('data', public.admin_report_row(r));
end;
$$;

-- POST /v1/admin/messages/:id/remove {reason, report_id?}. Everyone sees "message removed".
create function public.api_admin_message_remove(p_message_id uuid, p_report_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  msg public.messages;
  bad jsonb := public.admin_input_error(p_report_id, p_reason);
begin
  if uid is null then return public.admin_denied(); end if;
  if bad is not null then return bad; end if;
  select * into msg from public.messages where id = p_message_id and kind = 'user' for update;
  if msg.id is null then return public.api_error(404, 'NOT_FOUND', 'Message not found'); end if;
  if msg.removed_at is null then
    update public.messages set body = null, removed_at = now() where id = msg.id;
    perform public.admin_record(uid, p_report_id, 'message_remove', 'message', msg.id, p_reason);
  end if;
  return jsonb_build_object('data', public.admin_target_json('message', msg.id));
end;
$$;

-- POST /v1/admin/events/:id/hide|unhide {reason, report_id?}. Hidden events leave Discover,
-- stop joins and chat; the host still sees them.
create function public.api_admin_event_visibility(p_event_id uuid, p_hidden boolean, p_report_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  e public.events;
  wanted public.moderation_visibility := case when p_hidden then 'hidden' else 'visible' end;
  bad jsonb := public.admin_input_error(p_report_id, p_reason);
begin
  if uid is null then return public.admin_denied(); end if;
  if bad is not null then return bad; end if;
  select * into e from public.events where id = p_event_id and status <> 'draft' for update;
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if e.moderation_visibility <> wanted then
    update public.events set moderation_visibility = wanted, updated_at = now() where id = e.id;
    perform public.admin_record(uid, p_report_id, case when p_hidden then 'event_hide' else 'event_unhide' end,
      'event', e.id, p_reason);
  end if;
  return jsonb_build_object('data', public.admin_target_json('event', e.id));
end;
$$;

-- Same effect as the host cancelling: open requests expire and participants are notified.
-- The public reason never carries the moderator's note.
create function public.event_cancel_by_moderators(p_event_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  audience uuid[] := public.event_audience(p_event_id);
begin
  update public.event_memberships set status = 'expired', decided_at = now()
  where event_id = p_event_id and status in ('pending', 'waitlisted');
  update public.events
  set status = 'cancelled', cancelled_at = now(), cancel_reason = 'Cancelled by SportHop moderators',
    version = version + 1, updated_at = now()
  where id = p_event_id;
  perform public.event_notify(p_event_id, 'event_cancelled', 'event_cancelled:' || p_event_id, audience);
end;
$$;

-- POST /v1/admin/events/:id/cancel {reason, report_id?}. Only events that have not ended.
create function public.api_admin_event_cancel(p_event_id uuid, p_report_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  e public.events;
  bad jsonb := public.admin_input_error(p_report_id, p_reason);
begin
  if uid is null then return public.admin_denied(); end if;
  if bad is not null then return bad; end if;
  select * into e from public.events where id = p_event_id and status <> 'draft' for update;
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  if e.status = 'published' then
    if e.end_at <= now() then return public.api_error(409, 'EVENT_ENDED', 'This event has already ended'); end if;
    perform public.event_cancel_by_moderators(e.id);
    perform public.admin_record(uid, p_report_id, 'event_cancel', 'event', e.id, p_reason);
  elsif e.status = 'completed' then
    return public.api_error(409, 'EVENT_ENDED', 'This event has already ended');
  end if;
  return jsonb_build_object('data', public.admin_target_json('event', e.id));
end;
$$;

-- POST /v1/admin/users/:id/suspend {reason, report_id?}. Denies every write, the profile and
-- private reads (all keyed on an active account). Leaves the member's upcoming events and
-- cancels the upcoming events they host; affected members are notified by the worker.
create function public.api_admin_user_suspend(p_user_id uuid, p_report_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  a public.account_private;
  e public.events;
  m public.event_memberships;
  was public.membership_status;
  removed integer := 0;
  cancelled integer := 0;
  bad jsonb := public.admin_input_error(p_report_id, p_reason);
begin
  if uid is null then return public.admin_denied(); end if;
  if bad is not null then return bad; end if;
  select * into a from public.account_private where user_id = p_user_id for update;
  if a.user_id is null or p_user_id = public.deleted_member_id() then
    return public.api_error(404, 'NOT_FOUND', 'Member not found');
  end if;
  if exists (select 1 from public.staff_roles where user_id = p_user_id) then
    return public.api_error(409, 'STAFF_ACCOUNT', 'Remove the staff role before suspending this account');
  end if;
  if a.account_state = 'suspended' then
    return jsonb_build_object('data', public.admin_target_json('user', p_user_id));
  end if;
  if a.account_state not in ('active', 'pending') then
    return public.api_error(409, 'ACCOUNT_STATE', 'This account cannot be suspended');
  end if;
  update public.account_private set account_state = 'suspended', updated_at = now() where user_id = p_user_id;

  -- Lock events in id order, the same way every command locks one event.
  for e in
    select ev.* from public.events ev
    where ev.status = 'published' and ev.end_at > now()
      and (ev.host_id = p_user_id or (ev.start_at > now() and exists (select 1 from public.event_memberships x
        where x.event_id = ev.id and x.user_id = p_user_id and x.status in ('pending', 'waitlisted', 'accepted'))))
    order by ev.id
    for update
  loop
    if e.host_id = p_user_id then
      perform public.event_cancel_by_moderators(e.id);
      cancelled := cancelled + 1;
      continue;
    end if;
    select * into m from public.event_memberships
    where event_id = e.id and user_id = p_user_id and role = 'participant'
      and status in ('pending', 'waitlisted', 'accepted')
    for update;
    continue when m.id is null;
    was := m.status;
    update public.event_memberships set status = 'removed', decided_at = now(), removal_reason = 'suspended'
    where id = m.id returning * into m;
    if was = 'accepted' then perform public.event_place_opened(e, m); end if;
    removed := removed + 1;
  end loop;

  perform public.admin_record(uid, p_report_id, 'user_suspend', 'user', p_user_id, p_reason);
  return jsonb_build_object('data', public.admin_target_json('user', p_user_id)
    || jsonb_build_object('removed_from_events', removed, 'cancelled_events', cancelled));
end;
$$;

-- POST /v1/admin/users/:id/reactivate {reason, report_id?}. Back to active (or to onboarding if it
-- was never finished). Past removals and cancellations stay.
create function public.api_admin_user_reactivate(p_user_id uuid, p_report_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  a public.account_private;
  bad jsonb := public.admin_input_error(p_report_id, p_reason);
begin
  if uid is null then return public.admin_denied(); end if;
  if bad is not null then return bad; end if;
  select * into a from public.account_private where user_id = p_user_id for update;
  if a.user_id is null then return public.api_error(404, 'NOT_FOUND', 'Member not found'); end if;
  if a.account_state <> 'suspended' then
    return jsonb_build_object('data', public.admin_target_json('user', p_user_id));
  end if;
  update public.account_private
  set account_state = case when a.date_of_birth is not null and a.adult_confirmed_at is not null
        and a.terms_version is not null and a.privacy_version is not null and a.guidelines_version is not null
        and (select onboarding_state from public.profiles where id = p_user_id) = 'complete'
      then 'active'::public.account_state else 'pending'::public.account_state end,
    updated_at = now()
  where user_id = p_user_id;
  perform public.admin_record(uid, p_report_id, 'user_reactivate', 'user', p_user_id, p_reason);
  return jsonb_build_object('data', public.admin_target_json('user', p_user_id));
end;
$$;

-- PATCH /v1/admin/events/:id/attendance {user_id, attendance, reason, report_id?}. A correction
-- after a dispute; unlike the host, moderators are not limited to the 7-day window.
create function public.api_admin_attendance(p_event_id uuid, p_user_id uuid, p_attendance text,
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
      left(btrim(p_reason) || ' (member ' || p_user_id || ')', 1000));
  end if;
  return jsonb_build_object('data', jsonb_build_object('user_id', m.user_id, 'attendance', m.attendance));
end;
$$;

-- GET /v1/admin/users?q= — by name or exact ID; suspended accounts first. No email, no birth date.
create function public.api_admin_users(p_q text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  q text := btrim(translate(coalesce(p_q, ''), '%_', ''));  -- no wildcards from the search box
begin
  if uid is null then return public.admin_denied(); end if;
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(jsonb_build_object('id', x.id, 'display_name', x.display_name,
        'account_state', x.account_state, 'created_at', x.created_at)
      order by x.account_state <> 'suspended', x.display_name, x.id)
    from (select p.id, p.display_name, a.account_state, a.created_at
          from public.profiles p join public.account_private a on a.user_id = p.id
          where p.id <> public.deleted_member_id()
            and (q = '' and a.account_state = 'suspended'
              or q <> '' and (p.id::text = lower(q) or p.display_name ilike '%' || q || '%'))
          order by a.account_state <> 'suspended', p.display_name
          limit 50) x), '[]'));
end;
$$;

-- GET /v1/admin/users/:id — the member, their photos (any status), hosted events, reports against them.
create function public.api_admin_user(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  p public.profiles;
  a public.account_private;
begin
  if uid is null then return public.admin_denied(); end if;
  select * into p from public.profiles where id = p_user_id;
  select * into a from public.account_private where user_id = p_user_id;
  if p.id is null or a.user_id is null then return public.api_error(404, 'NOT_FOUND', 'Member not found'); end if;
  perform public.admin_read(uid, 'user', p.id);
  return jsonb_build_object('data', jsonb_build_object(
    'id', p.id, 'display_name', p.display_name, 'about', p.about, 'home_city_id', p.home_city_id,
    'onboarding_state', p.onboarding_state, 'account_state', a.account_state, 'created_at', a.created_at,
    'is_staff', exists (select 1 from public.staff_roles where user_id = p.id),
    'photos', coalesce((select jsonb_agg(jsonb_build_object('id', ph.id, 'slot', ph.slot,
        'review_status', ph.review_status, 'created_at', ph.created_at) order by ph.slot)
      from public.profile_photos ph where ph.owner_id = p.id), '[]'),
    'hosted_events', coalesce((select jsonb_agg(jsonb_build_object('id', e.id, 'title', e.title,
        'status', e.status, 'visibility', e.moderation_visibility, 'start_at', e.start_at) order by e.start_at desc)
      from (select * from public.events where host_id = p.id and status <> 'draft'
            order by start_at desc limit 20) e), '[]'),
    'reports', coalesce((select jsonb_agg(public.admin_report_row(r) order by r.created_at desc)
      from (select * from public.reports x where (x.target_type = 'user' and x.target_id = p.id)
              or (x.target_type = 'photo' and x.target_id in (select id from public.profile_photos where owner_id = p.id))
              or (x.target_type = 'message' and x.target_id in (select id from public.messages where author_id = p.id))
              or (x.target_type = 'event' and x.target_id in (select id from public.events where host_id = p.id))
            order by x.created_at desc limit 50) r), '[]'),
    'actions', public.admin_actions_json(p.id, null)));
end;
$$;

-- GET /v1/admin/events/:id — the event, its host and every membership with attendance. No chat:
-- messages are seen only as report evidence.
create function public.api_admin_event(p_event_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  e public.events;
begin
  if uid is null then return public.admin_denied(); end if;
  select * into e from public.events where id = p_event_id and status <> 'draft';
  if e.id is null then return public.api_error(404, 'NOT_FOUND', 'Event not found'); end if;
  perform public.admin_read(uid, 'event', e.id);
  return jsonb_build_object('data', public.admin_target_json('event', e.id) || jsonb_build_object(
    'description', e.description, 'sport_id', e.sport_id, 'city_id', e.city_id, 'venue_name', e.venue_name,
    'capacity', e.capacity, 'cancel_reason', e.cancel_reason, 'cancelled_at', e.cancelled_at,
    'host', jsonb_build_object('id', e.host_id,
      'display_name', (select display_name from public.profiles where id = e.host_id)),
    'members', coalesce((select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'display_name', p.display_name,
        'role', m.role, 'status', m.status, 'attendance', m.attendance) order by m.role, m.created_at)
      from public.event_memberships m join public.profiles p on p.id = m.user_id where m.event_id = e.id), '[]'),
    'actions', public.admin_actions_json(e.id, null)));
end;
$$;

-- GET /v1/admin/actions?target_id= — the decision log (newest 200).
create function public.api_admin_actions(p_target_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
begin
  if uid is null then return public.admin_denied(); end if;
  return jsonb_build_object('data', public.admin_actions_json(p_target_id, null));
end;
$$;

-- GET /v1/admin/photos/:id — any photo, whatever its review status; the API signs a short URL.
create function public.api_admin_photo_access(p_photo_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  ph public.profile_photos;
begin
  if uid is null then return public.admin_denied(); end if;
  select * into ph from public.profile_photos where id = p_photo_id;
  if ph.id is null then return public.api_error(404, 'NOT_FOUND', 'Photo not found'); end if;
  perform public.admin_read(uid, 'photo', ph.id);
  return jsonb_build_object('data', jsonb_build_object('id', ph.id), 'storage', jsonb_build_object('key', ph.storage_key));
end;
$$;

revoke execute on function public.admin_actor(), public.admin_denied(), public.admin_input_error(uuid, text),
  public.admin_record(uuid, uuid, text, public.report_target, uuid, text), public.admin_read(uuid, text, uuid),
  public.admin_actions_json(uuid, uuid), public.admin_report_row(public.reports),
  public.admin_target_json(public.report_target, uuid), public.event_cancel_by_moderators(uuid),
  public.api_admin_me(), public.api_admin_reports(text), public.api_admin_report(uuid),
  public.api_admin_report_update(uuid, text, text), public.api_admin_message_remove(uuid, uuid, text),
  public.api_admin_event_visibility(uuid, boolean, uuid, text), public.api_admin_event_cancel(uuid, uuid, text),
  public.api_admin_user_suspend(uuid, uuid, text), public.api_admin_user_reactivate(uuid, uuid, text),
  public.api_admin_attendance(uuid, uuid, text, uuid, text), public.api_admin_users(text),
  public.api_admin_user(uuid), public.api_admin_event(uuid), public.api_admin_actions(uuid),
  public.api_admin_photo_access(uuid)
  from public, anon, authenticated;
grant execute on function public.api_admin_me(), public.api_admin_reports(text), public.api_admin_report(uuid),
  public.api_admin_report_update(uuid, text, text), public.api_admin_message_remove(uuid, uuid, text),
  public.api_admin_event_visibility(uuid, boolean, uuid, text), public.api_admin_event_cancel(uuid, uuid, text),
  public.api_admin_user_suspend(uuid, uuid, text), public.api_admin_user_reactivate(uuid, uuid, text),
  public.api_admin_attendance(uuid, uuid, text, uuid, text), public.api_admin_users(text),
  public.api_admin_user(uuid), public.api_admin_event(uuid), public.api_admin_actions(uuid),
  public.api_admin_photo_access(uuid)
  to authenticated;
