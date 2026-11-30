-- Reverts 20261130120000_message_edit_reactions.sql: no edits or reactions. Edited texts stay.

create or replace function public.message_json(m public.messages, uid uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', m.id, 'event_id', m.event_id, 'sequence', m.sequence, 'kind', m.kind,
    'author', case when p.id is not null then jsonb_build_object(
      'id', p.id, 'display_name', p.display_name, 'photo_id', public.member_avatar(p.id)) end,
    'mine', m.author_id is not distinct from uid and m.kind = 'user',
    'body', m.body, 'removed', m.removed_at is not null, 'created_at', m.created_at,
    'client_message_id', case when m.author_id = uid then m.client_message_id end)
  from (select 1) one
  left join public.profiles p on p.id = m.author_id
$$;


drop function public.api_message_react(uuid, text);
drop function public.api_message_edit(uuid, text);
drop table public.message_reactions;
alter table public.messages drop column edited_at, drop column changed_at;
