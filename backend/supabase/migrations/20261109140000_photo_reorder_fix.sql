-- Reordering photos through the API failed: the first version moved rows through a temporary
-- table, which doesn't work when called over PostgREST. Instead, the unique slot check is made
-- deferrable (checked at the end of each statement), so one UPDATE can swap slots.
alter table public.profile_photos drop constraint profile_photos_owner_id_slot_key;
alter table public.profile_photos add constraint profile_photos_owner_id_slot_key
  unique (owner_id, slot) deferrable initially immediate;

create or replace function public.api_photos_reorder(p_photo_ids jsonb)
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

  update public.profile_photos set slot = array_position(ids, id) where owner_id = uid;
  return jsonb_build_object('data', public.me_json(uid));
end;
$$;
