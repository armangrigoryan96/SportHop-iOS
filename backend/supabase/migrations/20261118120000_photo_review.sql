-- SC-10 photo review. New photos wait for a moderator: until then only the owner sees them.
-- A photo in review still lets the member join and host (only a rejected or missing photo blocks
-- that). Photos uploaded before this migration stay approved. Approving or rejecting is a
-- moderator decision like the others: moderation_actions + audit_logs.

create or replace function public.photo_commit_upload(p_upload_id uuid, p_owner_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  up public.photo_uploads;
  old_key text;
begin
  if public.photo_owner_error(p_owner_id) is not null then
    return public.photo_owner_error(p_owner_id);
  end if;
  -- One owner's photo changes run one at a time, so parallel finalizes can't race on a slot.
  perform 1 from public.profiles where id = p_owner_id for update;
  select * into up from public.photo_uploads
  where id = p_upload_id and owner_id = p_owner_id and committed_at is null and expires_at > now()
  for update;
  if up.id is null then
    return public.api_error(404, 'NOT_FOUND', 'Upload not found or expired');
  end if;

  delete from public.profile_photos where owner_id = p_owner_id and slot = up.slot
  returning storage_key into old_key;
  insert into public.profile_photos (owner_id, storage_key, slot, review_status)
  values (p_owner_id, up.storage_key, up.slot, 'pending');
  update public.photo_uploads set committed_at = now() where id = up.id;

  return jsonb_build_object('data', public.me_json(p_owner_id),
    'storage', jsonb_build_object('remove_keys', to_jsonb(array_remove(array[old_key], null))));
end;
$$;

create or replace function public.me_json(uid uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  ap public.account_private;
  p public.profiles;
  sports jsonb;
  languages jsonb;
  countries jsonb;
  photos jsonb;
  has_approved_photo boolean;
  has_pending_photo boolean;
  age_verified boolean;
  needs_consent boolean;
  profile_missing text[] := '{}';
  participation_missing text[] := '{}';
  next_step text;
begin
  select * into ap from public.account_private where user_id = uid;
  select * into p from public.profiles where id = uid;
  if ap.user_id is null or p.id is null then
    return null;
  end if;

  select coalesce(jsonb_agg(sport_id order by sport_id), '[]') into sports
    from public.profile_sports where user_id = uid;
  select coalesce(jsonb_agg(language_code order by language_code), '[]') into languages
    from public.profile_languages where user_id = uid;
  select coalesce(jsonb_agg(country_code order by country_code), '[]') into countries
    from public.profile_countries_played where user_id = uid;
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
      'id', id, 'slot', slot, 'review_status', review_status, 'rejection_reason', rejection_reason))
      order by slot), '[]')
    into photos from public.profile_photos where owner_id = uid;
  select coalesce(bool_or(review_status = 'approved'), false), coalesce(bool_or(review_status = 'pending'), false)
    into has_approved_photo, has_pending_photo
    from public.profile_photos where owner_id = uid;

  age_verified := ap.date_of_birth is not null and ap.adult_confirmed_at is not null;
  needs_consent := age_verified and (
    ap.terms_version is distinct from public.current_legal_version('terms')
    or ap.privacy_version is distinct from public.current_legal_version('privacy')
    or ap.guidelines_version is distinct from public.current_legal_version('guidelines'));

  if p.display_name is null then profile_missing := array_append(profile_missing, 'display_name'); end if;
  if p.home_city_id is null then profile_missing := array_append(profile_missing, 'home_city'); end if;
  if jsonb_array_length(sports) = 0 then profile_missing := array_append(profile_missing, 'sports'); end if;
  if jsonb_array_length(languages) = 0 then profile_missing := array_append(profile_missing, 'languages'); end if;

  if not age_verified then participation_missing := array_append(participation_missing, 'age_verification'); end if;
  if needs_consent then participation_missing := array_append(participation_missing, 'consent'); end if;
  participation_missing := participation_missing || profile_missing;
  -- A photo waiting for review is enough to take part (others see it once approved); a rejected
  -- one is not. The key keeps its name for the apps.
  if not (has_approved_photo or has_pending_photo) then
    participation_missing := array_append(participation_missing, 'approved_photo');
  end if;

  next_step := case
    when ap.account_state = 'age_rejected' then 'blocked'
    when not age_verified then 'age_gate'
    when needs_consent then 'consent_update'
    when cardinality(profile_missing) > 0 then 'profile'
    when jsonb_array_length(photos) = 0 and not ('photos' = any (ap.skipped_steps)) then 'photos'
    when p.about = '' and not ('about' = any (ap.skipped_steps)) then 'about'
    else 'done'
  end;

  return jsonb_build_object(
    'id', uid,
    'account_state', ap.account_state,
    'onboarding', jsonb_build_object(
      'state', p.onboarding_state,
      'next_step', next_step,
      'age_verified', age_verified,
      'skipped_steps', to_jsonb(ap.skipped_steps),
      'accepted', jsonb_build_object(
        'terms', ap.terms_version, 'privacy', ap.privacy_version, 'guidelines', ap.guidelines_version),
      'profile_missing', to_jsonb(profile_missing)),
    'profile', jsonb_build_object(
      'display_name', p.display_name,
      'about', p.about,
      'home_city_id', p.home_city_id,
      'neighborhood', p.neighborhood,
      'home_country', p.home_country,
      'pronouns', p.pronouns,
      'show_countries_played', p.show_countries_played,
      'locale', p.locale,
      'sports', sports,
      'languages', languages,
      'countries_played', countries),
    'photos', photos,
    'participation', jsonb_build_object(
      'ready', ap.account_state = 'active' and cardinality(participation_missing) = 0,
      'missing', to_jsonb(participation_missing),
      'photo_review_pending', has_pending_photo and not has_approved_photo),
    'suggested_display_name', case when p.display_name is null then ap.provider_name end
  );
end;
$$;

-- Same as before, plus the photo queue size.
create or replace function public.api_admin_me()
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
    'open_reports', (select count(*) from public.reports where state <> 'closed'),
    'pending_photos', (select count(*) from public.profile_photos where review_status = 'pending')));
end;
$$;

-- GET /v1/admin/photos?state=pending|rejected|approved. The review queue is oldest first.
create function public.api_admin_photos(p_state text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  wanted text := coalesce(p_state, 'pending');
begin
  if uid is null then return public.admin_denied(); end if;
  if wanted not in ('pending', 'approved', 'rejected') then
    return public.api_error(400, 'VALIDATION', 'Unknown state', '{"state": "invalid"}');
  end if;
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(jsonb_build_object('id', ph.id, 'slot', ph.slot, 'review_status', ph.review_status,
        'created_at', ph.created_at,
        'owner', jsonb_build_object('id', ph.owner_id, 'display_name', p.display_name))
      order by case when wanted = 'pending' then extract(epoch from ph.created_at)
        else -extract(epoch from ph.created_at) end, ph.id)
    from (select * from public.profile_photos x where x.review_status::text = wanted
          order by case when wanted = 'pending' then x.created_at end, x.created_at desc limit 200) ph
    join public.profiles p on p.id = ph.owner_id), '[]'));
end;
$$;

-- POST /v1/admin/photos/:id/approve|reject {reason?, report_id?}. Rejecting needs a reason (kept
-- in the log); the member only sees "not approved" and can upload another photo. Approving an
-- approved photo, or rejecting a rejected one, changes nothing.
create function public.api_admin_photo_review(p_photo_id uuid, p_decision text, p_report_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := public.admin_actor();
  ph public.profile_photos;
  wanted public.photo_review_status;
  bad jsonb := case when p_decision = 'reject' then public.admin_input_error(p_report_id, p_reason)
    else public.admin_input_error(p_report_id, coalesce(nullif(btrim(p_reason), ''), 'approved')) end;
begin
  if uid is null then return public.admin_denied(); end if;
  if p_decision is null or p_decision not in ('approve', 'reject') then
    return public.api_error(404, 'NOT_FOUND', 'Not found');
  end if;
  if bad is not null then return bad; end if;
  wanted := case p_decision when 'approve' then 'approved' else 'rejected' end;
  -- Same lock order as the owner's own photo changes.
  perform 1 from public.profiles where id = (select owner_id from public.profile_photos where id = p_photo_id) for update;
  select * into ph from public.profile_photos where id = p_photo_id for update;
  if ph.id is null then return public.api_error(404, 'NOT_FOUND', 'Photo not found'); end if;
  if ph.review_status <> wanted then
    update public.profile_photos
    set review_status = wanted, rejection_reason = case when wanted = 'rejected' then 'guidelines' end
    where id = ph.id;
    perform public.admin_record(uid, p_report_id, 'photo_' || p_decision, 'photo', ph.id, coalesce(btrim(p_reason), ''));
  end if;
  return jsonb_build_object('data', public.admin_target_json('photo', ph.id));
end;
$$;

revoke execute on function public.api_admin_photos(text), public.api_admin_photo_review(uuid, text, uuid, text)
  from public, anon, authenticated;
grant execute on function public.api_admin_photos(text), public.api_admin_photo_review(uuid, text, uuid, text)
  to authenticated;
