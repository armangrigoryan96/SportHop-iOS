-- SC-09 follow-up from the phone check: one chat item per member and event in the inbox. A new
-- message moves that item to the top and makes it unread again, instead of adding a second one
-- after the chat was read. Push timing is unchanged (at most one a minute).

create or replace function public.chat_notify()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  r uuid;
begin
  if new.kind <> 'user' then return null; end if;
  for r in
    select m.user_id from public.event_memberships m
    left join public.chat_reads cr on cr.event_id = m.event_id and cr.user_id = m.user_id
    where m.event_id = new.event_id and m.status = 'accepted' and m.user_id <> new.author_id
      and not coalesce(cr.muted, false) and not public.blocked_between(m.user_id, new.author_id)
  loop
    update public.notifications set created_at = now(), read_at = null
    where owner_id = r and event_id = new.event_id and type = 'chat_activity';
    if not found then
      insert into public.notifications (owner_id, event_id, type) values (r, new.event_id, 'chat_activity');
    end if;
    if not exists (
        select 1 from public.outbox o
        where o.state = 'pending' and o.kind = 'push' and o.payload ->> 'event_id' = new.event_id::text
          and o.payload ->> 'user_id' = r::text and o.payload ->> 'type' = 'chat_activity') then
      perform public.outbox_enqueue('chat_activity:' || new.id || ':' || r, 'push',
        jsonb_build_object('user_id', r, 'event_id', new.event_id, 'type', 'chat_activity'),
        now() + interval '60 seconds');
    end if;
  end loop;
  return null;
end;
$$;

-- Items written before this change: keep the newest per member and event.
delete from public.notifications n
where n.type = 'chat_activity' and exists (
  select 1 from public.notifications newer
  where newer.type = 'chat_activity' and newer.owner_id = n.owner_id and newer.event_id = n.event_id
    and (newer.created_at, newer.id) > (n.created_at, n.id));

create unique index notifications_one_chat_item on public.notifications (owner_id, event_id)
  where type = 'chat_activity';
