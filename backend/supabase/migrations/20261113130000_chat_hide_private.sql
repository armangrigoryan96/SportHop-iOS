-- SC-08 follow-ups from the phone check.
--
-- "Delete for me": a member hides any user message from their own view only. Kept on the server,
-- so it holds after reinstall and on other devices; the message itself and everyone else's view
-- stay as they are. Hidden messages count as not there for the caller: history, unread counts and
-- the chat list's last activity all go through message_visible.
--
-- Event details: `private` now comes whenever the caller may read it (host and accepted members),
-- also for events that have no event_private row yet.

create table public.message_hides (
  user_id uuid not null references public.profiles (id) on delete cascade,
  message_id uuid not null references public.messages (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, message_id)
);
create index message_hides_message on public.message_hides (message_id);
alter table public.message_hides enable row level security;
revoke all on public.message_hides from public, anon, authenticated;

create or replace function public.message_visible(m public.messages, uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (m.author_id is null or not exists (
      select 1 from public.blocks b where b.blocker_id = uid and b.blocked_id = m.author_id))
    and not exists (select 1 from public.message_hides h where h.user_id = uid and h.message_id = m.id)
$$;

-- POST /v1/messages/:id/hide — any user message in a chat the caller can read, own or not.
-- Repeating it is harmless.
create function public.api_message_hide(p_message_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  msg public.messages;
begin
  if uid is null then return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required'); end if;
  select * into msg from public.messages where id = p_message_id and kind = 'user';
  if msg.id is null or not public.actor_can_read_event_private(msg.event_id, uid) then
    return public.api_error(404, 'NOT_FOUND', 'Message not found');
  end if;
  insert into public.message_hides (user_id, message_id) values (uid, msg.id) on conflict do nothing;
  return jsonb_build_object('data', jsonb_build_object('id', msg.id, 'hidden', true));
end;
$$;

-- Same as 20261112120000_my_events_attendance.sql except for `private`.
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
      'feedback', case when member then public.feedback_state(e, ms) end)));
end;
$$;

revoke execute on function public.api_message_hide(uuid) from public, anon, authenticated;
grant execute on function public.api_message_hide(uuid) to authenticated;
