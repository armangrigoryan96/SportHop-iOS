-- SC-10 text filter. Obvious abuse and spam in member-written text is refused on the server, for
-- every path that writes it (profile, events, chat, join requests). Rules live in a table and
-- change without an app release:
--   insert into public.text_filter_rules (kind, value, category, note) values ('word', '...', 'abuse', '...');
-- 'word' matches the start of a word after normalization (so a stem also catches its endings);
-- 'regex' is a case-insensitive regular expression on the NFKC-normalized text.
-- Only changed text is checked, so existing data never blocks other edits. Reports are not
-- filtered (they quote abuse), and this complements human moderation; it does not replace it.

create table public.text_filter_rules (
  id bigint generated always as identity primary key,
  kind text not null check (kind in ('word', 'regex')),
  value text not null check (char_length(btrim(value)) between 1 and 200),
  category text not null check (category in ('abuse', 'spam')),
  enabled boolean not null default true,
  note text not null default '' check (char_length(note) <= 300),
  created_at timestamptz not null default now(),
  -- A broken expression would block every write: compiling it here refuses it instead.
  check (kind <> 'regex' or ('' ~* value) is not null)
);
alter table public.text_filter_rules enable row level security;
revoke all on public.text_filter_rules from anon, authenticated;

-- Comparable form of a text: NFKC, lower case, invisible characters dropped, Cyrillic look-alikes
-- and common digit/symbol swaps folded to Latin, anything else that isn't a letter or digit
-- turned into a space, runs of three or more equal letters collapsed (two stay: "nigger" must not
-- become "niger" and match Nigeria). Padded with spaces so a word start is ' ' || word.
create function public.text_skeleton(t text)
returns text
language sql
immutable
set search_path = ''
as $$
  select ' ' || btrim(regexp_replace(regexp_replace(
    -- Cyrillic capitals are lowered by hand: lower() depends on the database locale.
    translate(lower(translate(normalize(coalesce(t, ''), nfkc),
        'АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯІЈ', 'абвгдеёжзийклмнопрстуфхцчшщъыьэюяіј')),
      'аеёорсухкмтнвіј0@$1!' || chr(173) || chr(8203) || chr(8204) || chr(8205) || chr(8288) || chr(65279),
      'aeeopcyxkmthbijoasii'),
    '[^a-z0-9бгджзийлпфцчшщъыьэюя]+', ' ', 'g'),
    '(.)\1\1+', '\1', 'g')) || ' '
$$;

create function public.text_allowed(t text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select t is null or btrim(t) = '' or not exists (
    select 1 from public.text_filter_rules r
    where r.enabled and case r.kind
      when 'word' then strpos(public.text_skeleton(t), ' ' || btrim(public.text_skeleton(r.value))) > 0
      else lower(normalize(t, nfkc)) ~* r.value end)
$$;

-- Trigger arguments are 'column:api_field'. A refused text aborts the command with SQLSTATE SH400;
-- the API turns it into 400 TEXT_NOT_ALLOWED with field_errors {api_field: "inappropriate"}.
create function public.text_filter_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  arg text;
  val text;
begin
  foreach arg in array tg_argv loop
    val := to_jsonb(new) ->> split_part(arg, ':', 1);
    continue when tg_op = 'UPDATE' and val is not distinct from (to_jsonb(old) ->> split_part(arg, ':', 1));
    if not public.text_allowed(val) then
      raise exception using errcode = 'SH400', message = 'TEXT_NOT_ALLOWED', detail = split_part(arg, ':', 2);
    end if;
  end loop;
  return new;
end;
$$;

create trigger profiles_text_filter before insert or update on public.profiles
  for each row execute function public.text_filter_guard(
    'display_name:display_name', 'about:about', 'neighborhood:neighborhood', 'pronouns:pronouns');
create trigger events_text_filter before insert or update on public.events
  for each row execute function public.text_filter_guard(
    'title:title', 'description:description', 'equipment_notes:equipment_notes',
    'cancellation_note:cancellation_note', 'venue_name:venue', 'venue_address:venue', 'cancel_reason:reason');
create trigger messages_text_filter before insert or update on public.messages
  for each row when (new.kind = 'user') execute function public.text_filter_guard('body:text');
create trigger memberships_text_filter before insert or update on public.event_memberships
  for each row execute function public.text_filter_guard('request_note:note');

revoke execute on function public.text_skeleton(text), public.text_allowed(text), public.text_filter_guard()
  from public, anon, authenticated;

-- Starting rules: strong profanity and slurs (EN, RU) and two spam shapes. Mild words are left to
-- reports. Extend or switch off rows here; no deploy needed.
insert into public.text_filter_rules (kind, value, category, note) values
  ('word', 'fuck', 'abuse', 'EN profanity'),
  ('word', 'motherfuck', 'abuse', 'EN profanity'),
  ('word', 'cunt', 'abuse', 'EN profanity'),
  ('word', 'whore', 'abuse', 'EN insult'),
  ('word', 'nigger', 'abuse', 'EN slur'),
  ('word', 'nigga', 'abuse', 'EN slur'),
  ('word', 'faggot', 'abuse', 'EN slur'),
  ('word', 'хуй', 'abuse', 'RU profanity'),
  ('word', 'хуе', 'abuse', 'RU profanity'),
  ('word', 'хуя', 'abuse', 'RU profanity'),
  ('word', 'пизд', 'abuse', 'RU profanity'),
  ('word', 'ёб', 'abuse', 'RU profanity (е/ё fold together, so this covers еб-)'),
  ('word', 'заеб', 'abuse', 'RU profanity'),
  ('word', 'уеб', 'abuse', 'RU profanity'),
  ('word', 'выеб', 'abuse', 'RU profanity'),
  ('word', 'долбоеб', 'abuse', 'RU insult'),
  ('word', 'долбаеб', 'abuse', 'RU insult'),
  ('word', 'бляд', 'abuse', 'RU profanity'),
  ('word', 'блять', 'abuse', 'RU profanity'),
  ('word', 'сука', 'abuse', 'RU insult'),
  ('word', 'суки', 'abuse', 'RU insult'),
  ('word', 'мудак', 'abuse', 'RU insult'),
  ('word', 'пидор', 'abuse', 'RU slur'),
  ('word', 'пидар', 'abuse', 'RU slur'),
  ('word', 'гандон', 'abuse', 'RU insult'),
  ('word', 'шлюх', 'abuse', 'RU insult'),
  ('word', 'залуп', 'abuse', 'RU profanity'),
  ('regex', '((https?://|www\.)\S+.*){3,}', 'spam', 'three or more links'),
  ('regex', '(\S)\1{14,}', 'spam', 'one character repeated 15+ times');
