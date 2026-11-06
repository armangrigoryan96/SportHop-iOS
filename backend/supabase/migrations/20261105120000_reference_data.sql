-- SC-01/SC-02 reference data: cities, sports, feature flags and versioned legal documents.
-- Deny-by-default: RLS is on and clients have no direct table access; reads go through
-- security-definer functions (see 20261105120300_api_functions.sql).

create table public.cities (
  id text primary key check (id ~ '^[a-z0-9_]{2,40}$'),
  names jsonb not null check (jsonb_typeof(names) = 'object' and names ? 'en'),
  country_code text not null check (country_code ~ '^[A-Z]{2}$'),
  timezone text not null,
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  lat double precision not null check (lat between -90 and 90),
  lng double precision not null check (lng between -180 and 180),
  is_active boolean not null default true,
  browsing_enabled boolean not null default false,
  publishing_enabled boolean not null default false,
  sort_order integer not null default 0
);

create table public.sports (
  id text primary key check (id ~ '^[a-z0-9_]{2,40}$'),
  names jsonb not null check (jsonb_typeof(names) = 'object' and names ? 'en'),
  is_active boolean not null default true,
  sort_order integer not null default 0
);

create table public.feature_flags (
  name text primary key check (name ~ '^[a-z0-9_]{2,60}$'),
  enabled boolean not null default false
);

-- Terms, privacy policy and community guidelines. Exactly one current version per kind;
-- account_private records which version each user accepted.
create table public.legal_documents (
  kind text not null check (kind in ('terms', 'privacy', 'guidelines')),
  version text not null check (version ~ '^[0-9A-Za-z._-]{1,32}$'),
  url text not null check (url ~ '^https://'),
  published_at timestamptz not null default now(),
  is_current boolean not null default false,
  primary key (kind, version)
);
create unique index legal_documents_one_current on public.legal_documents (kind) where is_current;

alter table public.cities enable row level security;
alter table public.sports enable row level security;
alter table public.feature_flags enable row level security;
alter table public.legal_documents enable row level security;
revoke all on public.cities, public.sports, public.feature_flags, public.legal_documents
  from anon, authenticated;

insert into public.cities
  (id, names, country_code, timezone, currency, lat, lng, browsing_enabled, publishing_enabled, sort_order)
values
  ('tbilisi', '{"en":"Tbilisi","ru":"Тбилиси"}', 'GE', 'Asia/Tbilisi', 'GEL', 41.7151, 44.8271, true, true, 1),
  ('yerevan', '{"en":"Yerevan","ru":"Ереван"}', 'AM', 'Asia/Yerevan', 'AMD', 40.1792, 44.4991, true, true, 2),
  -- Moscow activation is a separate release gate.
  ('moscow', '{"en":"Moscow","ru":"Москва"}', 'RU', 'Europe/Moscow', 'RUB', 55.7558, 37.6173, false, false, 3);

insert into public.sports (id, names, sort_order) values
  ('football', '{"en":"Football","ru":"Футбол"}', 1),
  ('tennis', '{"en":"Tennis","ru":"Теннис"}', 2),
  ('basketball', '{"en":"Basketball","ru":"Баскетбол"}', 3),
  ('volleyball', '{"en":"Volleyball","ru":"Волейбол"}', 4),
  ('badminton', '{"en":"Badminton","ru":"Бадминтон"}', 5),
  ('padel', '{"en":"Padel","ru":"Падел"}', 6),
  ('running', '{"en":"Running","ru":"Бег"}', 7),
  ('table_tennis', '{"en":"Table tennis","ru":"Настольный теннис"}', 8);

insert into public.feature_flags (name, enabled) values
  ('event_creation', true),
  ('waitlist', true),
  ('external_group_links', true);

-- Draft versions until the owner publishes final texts on their domain.
insert into public.legal_documents (kind, version, url, is_current) values
  ('terms', '2026-11-05', 'https://sporthop.app/terms', true),
  ('privacy', '2026-11-05', 'https://sporthop.app/privacy', true),
  ('guidelines', '2026-11-05', 'https://sporthop.app/community-guidelines', true);
