-- SC-03 profile photos. The app uploads a JPEG (≤1600 px, already re-encoded on the device) to a
-- one-time signed URL; the `api` function then checks it, strips all metadata (EXIF/GPS) and only
-- then commits it to a slot. Files stay private: every view goes through a signed URL that expires
-- within five minutes. Until moderation arrives (SC-10), committed photos are approved directly.

create table public.photo_uploads (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles (id) on delete cascade,
  slot smallint not null check (slot between 1 and 3),
  storage_key text not null unique,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '24 hours',
  committed_at timestamptz
);
create index photo_uploads_owner_created on public.photo_uploads (owner_id, created_at);

alter table public.photo_uploads enable row level security;
revoke all on public.photo_uploads from anon, authenticated;

-- Who may add or change photos: age-checked accounts that aren't suspended, rejected or leaving.
create function public.photo_owner_error(uid uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when uid is null then public.api_error(401, 'UNAUTHENTICATED', 'Sign in required')
    when a.user_id is null or a.date_of_birth is null then public.api_error(409, 'AGE_GATE_REQUIRED', 'Complete the age check first')
    when a.account_state = 'suspended' then public.api_error(403, 'ACCOUNT_SUSPENDED', 'Account suspended')
    when a.account_state = 'age_rejected' then public.api_error(403, 'AGE_REQUIREMENT_NOT_MET', 'SportHop is for adults 18+')
    when a.account_state = 'deletion_requested' then public.api_error(403, 'ACCOUNT_DELETION_PENDING', 'Account deletion requested')
  end
  from (select uid as id) u left join public.account_private a on a.user_id = u.id
$$;

-- POST /v1/me/photos/upload-intent {slot}. Also hands back this user's expired, never-finished
-- uploads so their files get removed. `storage` is for the api function only, never the client.
create function public.api_photo_upload_intent(p_slot integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  err jsonb := public.photo_owner_error(uid);
  up public.photo_uploads;
  stale text[];
begin
  if err is not null then return err; end if;
  if p_slot is null or p_slot not between 1 and 3 then
    return public.api_error(400, 'VALIDATION', 'Slot must be 1, 2 or 3', '{"slot": "invalid"}');
  end if;
  if (select count(*) from public.photo_uploads
      where owner_id = uid and created_at > now() - interval '1 hour') >= 10 then
    return public.api_error(429, 'RATE_LIMITED', 'Too many photo uploads, try again later');
  end if;

  with gone as (
    delete from public.photo_uploads
    where owner_id = uid and committed_at is null and expires_at < now()
    returning storage_key)
  select coalesce(array_agg(storage_key), '{}') into stale from gone;

  insert into public.photo_uploads (owner_id, slot, storage_key)
  values (uid, p_slot, uid::text || '/' || gen_random_uuid()::text || '.jpg')
  returning * into up;

  return jsonb_build_object(
    'data', jsonb_build_object('upload_id', up.id, 'slot', up.slot),
    'storage', jsonb_build_object('upload_key', up.storage_key, 'remove_keys', to_jsonb(stale)));
end;
$$;

-- First half of POST /v1/me/photos/:upload_id/finalize: which file to check.
create function public.api_photo_upload_key(p_upload_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  err jsonb := public.photo_owner_error(uid);
  up public.photo_uploads;
begin
  if err is not null then return err; end if;
  select * into up from public.photo_uploads
  where id = p_upload_id and owner_id = uid and committed_at is null and expires_at > now();
  if up.id is null then
    return public.api_error(404, 'NOT_FOUND', 'Upload not found or expired');
  end if;
  return jsonb_build_object('data', jsonb_build_object('upload_id', up.id),
    'storage', jsonb_build_object('key', up.storage_key));
end;
$$;

-- Second half of finalize, called by the api function (service role) only after the file passed
-- its checks, so clients can't commit an unchecked file through PostgREST. Replacing a slot
-- returns the old file for removal.
create function public.photo_commit_upload(p_upload_id uuid, p_owner_id uuid)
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
  values (p_owner_id, up.storage_key, up.slot, 'approved');
  update public.photo_uploads set committed_at = now() where id = up.id;

  return jsonb_build_object('data', public.me_json(p_owner_id),
    'storage', jsonb_build_object('remove_keys', to_jsonb(array_remove(array[old_key], null))));
end;
$$;

-- Finalize failed its checks: forget the upload and remove its file. Service role only.
create function public.photo_discard_upload(p_upload_id uuid, p_owner_id uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  delete from public.photo_uploads where id = p_upload_id and owner_id = p_owner_id and committed_at is null
$$;

-- PATCH /v1/me/photos/order {photo_ids}: all of the user's photos, first = avatar.
create function public.api_photos_reorder(p_photo_ids jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  err jsonb := public.photo_owner_error(uid);
  ids uuid[];
begin
  if err is not null then return err; end if;
  begin
    select array_agg(e::uuid order by n) into ids
    from jsonb_array_elements_text(p_photo_ids) with ordinality x(e, n);
  exception when others then
    return public.api_error(400, 'VALIDATION', 'photo_ids must be an array of photo IDs', '{"photo_ids": "invalid"}');
  end;
  perform 1 from public.profiles where id = uid for update;
  if ids is null or cardinality(ids) <> (select count(distinct x) from unnest(ids) x)
    or (select array_agg(id order by id) from public.profile_photos where owner_id = uid)
       is distinct from (select array_agg(x order by x) from unnest(ids) x) then
    return public.api_error(400, 'VALIDATION', 'Send each of your photos exactly once', '{"photo_ids": "mismatch"}');
  end if;

  create temp table if not exists pg_temp.photo_reorder (like public.profile_photos) on commit drop;
  delete from pg_temp.photo_reorder;
  with moved as (delete from public.profile_photos where owner_id = uid returning *)
  insert into pg_temp.photo_reorder select * from moved;
  insert into public.profile_photos (id, owner_id, storage_key, slot, review_status, rejection_reason, created_at)
  select p.id, p.owner_id, p.storage_key, array_position(ids, p.id), p.review_status, p.rejection_reason, p.created_at
  from pg_temp.photo_reorder p;

  return jsonb_build_object('data', public.me_json(uid));
end;
$$;

-- DELETE /v1/me/photos/:id. Deleting the last approved photo is allowed; readiness in /v1/me
-- then reports approved_photo as missing.
create function public.api_photo_delete(p_photo_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  key text;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required');
  end if;
  perform 1 from public.profiles where id = uid for update;
  delete from public.profile_photos where id = p_photo_id and owner_id = uid returning storage_key into key;
  if key is null then
    return public.api_error(404, 'NOT_FOUND', 'Photo not found');
  end if;
  return jsonb_build_object('data', public.me_json(uid),
    'storage', jsonb_build_object('remove_keys', jsonb_build_array(key)));
end;
$$;

-- GET /v1/photos/:id — which file a signed URL may be issued for. Owners see all their photos;
-- others only approved photos of profiles they may view (same rules as GET /v1/profiles/:id).
create function public.api_photo_access(p_photo_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  ph public.profile_photos;
begin
  if uid is null then
    return public.api_error(401, 'UNAUTHENTICATED', 'Sign in required');
  end if;
  select * into ph from public.profile_photos where id = p_photo_id;
  if ph.id is null or (ph.owner_id <> uid and (
      ph.review_status <> 'approved'
      or public.api_profile(ph.owner_id) ? 'error')) then
    return public.api_error(404, 'NOT_FOUND', 'Photo not found');
  end if;
  return jsonb_build_object('data', jsonb_build_object('id', ph.id),
    'storage', jsonb_build_object('key', ph.storage_key));
end;
$$;

revoke execute on function public.photo_owner_error(uuid), public.api_photo_upload_intent(integer),
  public.api_photo_upload_key(uuid), public.photo_commit_upload(uuid, uuid),
  public.photo_discard_upload(uuid, uuid), public.api_photos_reorder(jsonb),
  public.api_photo_delete(uuid), public.api_photo_access(uuid)
  from public, anon, authenticated;
grant execute on function public.api_photo_upload_intent(integer), public.api_photo_upload_key(uuid),
  public.api_photos_reorder(jsonb), public.api_photo_delete(uuid), public.api_photo_access(uuid)
  to authenticated;
grant execute on function public.photo_commit_upload(uuid, uuid), public.photo_discard_upload(uuid, uuid)
  to service_role;
