-- SC-10 account deletion. The request takes effect at once: the account stops being active (every
-- API and realtime check fails), upcoming hosted events are cancelled, upcoming places are given
-- up, push tokens are dropped and the API revokes all sessions. The worker then removes the
-- personal data and the auth user (identities, sessions) well within seven days. Past events keep
-- their history under an anonymous "Deleted member" host. Reports about the member keep their
-- restricted evidence for moderators; their retention is a separate rule.
-- All functions here are for the API and worker (service role) only.

-- Owner of past events whose host deleted their account. It has no identity to sign in with and
-- is never active, so it appears nowhere except as the host name of old events.
insert into auth.users (id, email)
values ('00000000-0000-4000-8000-000000000001', 'deleted-member@sporthop.invalid')
on conflict (id) do nothing;
update public.profiles set display_name = 'Deleted member'
where id = '00000000-0000-4000-8000-000000000001';

create function public.deleted_member_id()
returns uuid
language sql
immutable
set search_path = ''
as $$ select '00000000-0000-4000-8000-000000000001'::uuid $$;

-- POST /v1/me/delete-account (after the API checked the sign-in is recent). Repeating it returns
-- the open job.
create function public.account_deletion_request(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  a public.account_private;
  job public.deletion_jobs;
  e public.events;
  m public.event_memberships;
  was public.membership_status;
  audience uuid[];
begin
  select * into a from public.account_private where user_id = p_user_id for update;
  if a.user_id is null or p_user_id = public.deleted_member_id() then
    return public.api_error(404, 'NOT_FOUND', 'Account not found');
  end if;
  select * into job from public.deletion_jobs where user_id = p_user_id and state <> 'done';
  if job.id is not null then
    return jsonb_build_object('data', jsonb_build_object('state', 'deletion_requested',
      'requested_at', job.requested_at, 'job_id', job.id));
  end if;

  update public.account_private
  set account_state = 'deletion_requested', deletion_requested_at = now(), updated_at = now()
  where user_id = p_user_id;

  -- Hosted: drafts go, upcoming events are cancelled with a notice to everyone involved.
  delete from public.events where host_id = p_user_id and status = 'draft';
  for e in
    select * from public.events
    where host_id = p_user_id and status = 'published' and end_at > now()
    order by id for update
  loop
    audience := public.event_audience(e.id);
    update public.event_memberships set status = 'expired', decided_at = now()
    where event_id = e.id and status in ('pending', 'waitlisted');
    update public.events
    set status = 'cancelled', cancelled_at = now(), cancel_reason = 'The organizer deleted their account.',
      version = version + 1, updated_at = now()
    where id = e.id;
    perform public.event_notify(e.id, 'event_cancelled', 'event_cancelled:' || e.id, audience);
  end loop;

  -- Joined: upcoming places and requests are given up; the host hears about a freed place.
  for e in
    select ev.* from public.events ev
    where ev.status = 'published' and ev.start_at > now() and exists (
      select 1 from public.event_memberships x
      where x.event_id = ev.id and x.user_id = p_user_id and x.role = 'participant'
        and x.status in ('pending', 'waitlisted', 'accepted'))
    order by ev.id for update
  loop
    select * into m from public.event_memberships
    where event_id = e.id and user_id = p_user_id for update;
    was := m.status;
    update public.event_memberships set status = 'left', decided_at = now()
    where id = m.id returning * into m;
    if was = 'accepted' then
      perform public.event_notify(e.id, 'member_left',
        'member_left:' || m.id || ':' || public.ms_epoch(m.decided_at), array[e.host_id]);
      perform public.event_place_opened(e, m);
    end if;
  end loop;

  delete from public.device_tokens where owner_id = p_user_id;
  insert into public.deletion_jobs (user_id) values (p_user_id) returning * into job;
  perform public.outbox_enqueue('account_deletion:' || job.id, 'account_deletion', jsonb_build_object('job_id', job.id));
  insert into public.audit_logs (actor_id, action, target_type, target_id)
  values (p_user_id, 'account.delete_request', 'deletion_job', job.id);
  return jsonb_build_object('data', jsonb_build_object('state', 'deletion_requested',
    'requested_at', job.requested_at, 'job_id', job.id));
end;
$$;

-- Worker step 1: claims the job and lists the stored files to remove.
create function public.account_deletion_prepare(p_job_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  job public.deletion_jobs;
begin
  update public.deletion_jobs set state = 'processing', attempts = attempts + 1, updated_at = now()
  where id = p_job_id and state <> 'done'
  returning * into job;
  if job.id is null then return jsonb_build_object('done', true); end if;
  return jsonb_build_object('done', false, 'user_id', job.user_id, 'storage_keys', coalesce((
    select jsonb_agg(k) from (
      select storage_key k from public.profile_photos where owner_id = job.user_id
      union select storage_key from public.photo_uploads where owner_id = job.user_id) keys), '[]'));
end;
$$;

-- Worker step 2 (after the files are gone): removes the personal rows. Safe to repeat.
create function public.account_deletion_purge(p_job_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select user_id from public.deletion_jobs where id = p_job_id);
begin
  if uid is null then return; end if;
  -- Messages become tombstones; the author link goes with the profile.
  update public.messages set body = null, removed_at = coalesce(removed_at, now())
  where author_id = uid and body is not null;
  -- Private instructions of hosted events go; their history stays under the anonymous host.
  delete from public.event_private where event_id in (select id from public.events where host_id = uid);
  update public.events set host_id = public.deleted_member_id(), updated_at = now() where host_id = uid;
  delete from public.event_memberships
  where user_id = public.deleted_member_id() and event_id in (
    select event_id from public.event_memberships where user_id = uid and role = 'host');
  update public.event_memberships set user_id = public.deleted_member_id()
  where user_id = uid and role = 'host';
  delete from public.profile_photos where owner_id = uid;
  delete from public.photo_uploads where owner_id = uid;
  delete from public.device_tokens where owner_id = uid;
  delete from public.notifications where owner_id = uid;
  -- Everything else that names the member cascades from the profile when the worker deletes the
  -- auth user: sports, languages, countries, memberships, payments, feedback, reads, hides,
  -- settings, blocks, account_private. Reports, audit and analytics lose the account link.
end;
$$;

-- Worker step 3: records the outcome. The auth user is deleted by the worker in between.
create function public.account_deletion_finish(p_job_id uuid, p_error text)
returns void
language sql
security definer
set search_path = ''
as $$
  update public.deletion_jobs
  set state = case when p_error is null then 'done' else 'failed' end::public.deletion_state,
    last_error = left(p_error, 1000), updated_at = now(),
    completed_at = case when p_error is null then now() end
  where id = p_job_id and state <> 'done'
$$;

revoke execute on function public.deleted_member_id(), public.account_deletion_request(uuid),
  public.account_deletion_prepare(uuid), public.account_deletion_purge(uuid),
  public.account_deletion_finish(uuid, text)
  from public, anon, authenticated;
grant execute on function public.account_deletion_request(uuid), public.account_deletion_prepare(uuid),
  public.account_deletion_purge(uuid), public.account_deletion_finish(uuid, text)
  to service_role;
