-- SC-10 release metrics for the moderator site (GET /v1/admin/metrics?days=N). Aggregates only:
-- no per-member lists or rankings. Test accounts (email ending in .test or .invalid: demo seeds,
-- test fixtures, the deleted-member tombstone) are left out. The API error rate is not in the
-- database: read it in Supabase → Edge Functions → api → Invocations (see backend/RUNBOOK.md).

create function public.metrics_test_account(uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select email ~* '\.(test|invalid)$' from auth.users where id = uid), true)
$$;

create function public.metrics_hours(t interval)
returns numeric
language sql
immutable
set search_path = ''
as $$ select round((extract(epoch from t) / 3600)::numeric, 1) $$;

create function public.api_admin_metrics(p_days integer)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  days integer := coalesce(p_days, 30);
  since timestamptz;
begin
  if uid is null then return public.admin_denied(); end if;
  if days not between 1 and 365 then
    return public.api_error(400, 'VALIDATION', 'Days must be 1 to 365', '{"days": "range"}');
  end if;
  since := now() - make_interval(days => days);

  return jsonb_build_object('data', jsonb_build_object(
    'days', days,
    'generated_at', now(),

    -- Accounts created in the window and how many finished onboarding.
    'signups', (select jsonb_build_object('started', count(*),
        'completed', count(*) filter (where p.onboarding_state = 'complete'))
      from public.account_private a join public.profiles p on p.id = a.user_id
      where a.created_at >= since and not public.metrics_test_account(a.user_id)),

    -- Upload to moderator approval, for photos approved in the window.
    'photo_approval_hours', (select jsonb_build_object('count', count(*),
        'median', public.metrics_hours(percentile_cont(0.5) within group (order by w.waited)),
        'p90', public.metrics_hours(percentile_cont(0.9) within group (order by w.waited)))
      from (select min(m.created_at) - ph.created_at waited
            from public.moderation_actions m join public.profile_photos ph on ph.id = m.target_id
            where m.action = 'photo_approve' and m.created_at >= since and not public.metrics_test_account(ph.owner_id)
            group by ph.id, ph.created_at) w),

    -- Join requests decided in the window: how many were accepted, and how long they waited.
    'requests', (select jsonb_build_object('decided', count(*),
        'accepted', count(*) filter (where m.status = 'accepted'),
        'median_hours_to_accept', public.metrics_hours(
          percentile_cont(0.5) within group (order by m.decided_at - m.requested_at) filter (where m.status = 'accepted')))
      from public.event_memberships m
      where m.role = 'participant' and m.decided_at >= since and m.status in ('accepted', 'declined', 'expired')
        and not public.metrics_test_account(m.user_id)),

    -- Accepted players of events that ended in the window. Unknown means the host did not mark it;
    -- it is not counted as a no-show.
    'attendance', (select jsonb_build_object('players', count(*),
        'attended', count(*) filter (where m.attendance = 'attended'),
        'no_show', count(*) filter (where m.attendance = 'no_show'),
        'unknown', count(*) filter (where m.attendance = 'unknown'))
      from public.event_memberships m join public.events e on e.id = m.event_id
      where m.role = 'participant' and m.status = 'accepted' and e.status = 'completed'
        and e.end_at >= since and e.end_at <= now() and not public.metrics_test_account(m.user_id)),

    -- Players who attended an event that ended 30+ days ago (within the window shifted by 30 days):
    -- how many attended another one in the 30 days after it.
    'repeat_30d', (select jsonb_build_object('players', count(*), 'returned', count(*) filter (where r.returned))
      from (select a.user_id, bool_or(exists (
                select 1 from public.event_memberships m2 join public.events e2 on e2.id = m2.event_id
                where m2.user_id = a.user_id and m2.attendance = 'attended'
                  and e2.end_at > a.end_at and e2.end_at <= a.end_at + interval '30 days')) returned
            from (select m.user_id, e.end_at from public.event_memberships m join public.events e on e.id = m.event_id
                  where m.role = 'participant' and m.attendance = 'attended'
                    and e.end_at >= since - interval '30 days' and e.end_at < now() - interval '30 days'
                    and not public.metrics_test_account(m.user_id)) a
            group by a.user_id) r),

    -- Failures are reported by the apps (analytics "message_send_failed"); sent is what arrived.
    'messages', jsonb_build_object(
      'sent', (select count(*) from public.messages m
        where m.kind = 'user' and m.created_at >= since and not public.metrics_test_account(m.author_id)),
      'send_failures', (select count(*) from public.analytics_events x
        where x.event_name = 'message_send_failed' and x.received_at >= since
          and (x.account_id is null or not public.metrics_test_account(x.account_id)))),

    -- Right now: background work and moderation queues.
    'outbox', (select jsonb_build_object(
        'pending', count(*) filter (where state = 'pending'),
        'failed', count(*) filter (where state = 'failed'),
        'oldest_due_minutes', round((extract(epoch from now() - min(due_at) filter (where state in ('pending', 'failed') and due_at <= now())) / 60)::numeric))
      from public.outbox),
    'moderation', jsonb_build_object(
      'open_reports', (select count(*) from public.reports where state <> 'closed'),
      'urgent_reports', (select count(*) from public.reports
        where state <> 'closed' and reason in ('harassment', 'inappropriate_content')),
      'oldest_report_hours', (select public.metrics_hours(now() - min(created_at)) from public.reports where state <> 'closed'),
      'pending_photos', (select count(*) from public.profile_photos where review_status = 'pending'),
      'oldest_photo_hours', (select public.metrics_hours(now() - min(created_at)) from public.profile_photos where review_status = 'pending'),
      'deletions_waiting', (select count(*) from public.deletion_jobs where state <> 'done'))));
end;
$$;

revoke execute on function public.metrics_test_account(uuid), public.metrics_hours(interval),
  public.api_admin_metrics(integer) from public, anon, authenticated;
grant execute on function public.api_admin_metrics(integer) to authenticated;
