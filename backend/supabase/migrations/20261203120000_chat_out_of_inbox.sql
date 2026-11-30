-- Ticket 29: new chat messages show as a count on the Chat tab, not in the inbox (bell). The push
-- stays. chat_notify copied from 20261129120000_private_chats.sql without the inbox row; the
-- chat_activity items already in inboxes are removed.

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
      and (new.thread_member_id is null or public.thread_party(new.event_id, new.thread_member_id, m.user_id))
      and not coalesce(cr.muted, false) and not public.blocked_between(m.user_id, new.author_id)
  loop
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

delete from public.notifications where type = 'chat_activity';
