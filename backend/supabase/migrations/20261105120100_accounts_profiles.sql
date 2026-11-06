-- SC-02 accounts: private account data, profiles (not yet discoverable until onboarding is
-- complete), profile join tables and photo slots used for participation readiness.
-- Supabase Auth owns email and identities; nothing here duplicates them.

create type public.account_state as enum (
  'pending',            -- signed in, onboarding not finished; no discoverable profile
  'active',             -- 18+ verified and mandatory profile fields complete
  'age_rejected',       -- under-18 at the age gate; can never activate (support can review)
  'suspended',
  'deletion_requested'
);

create type public.onboarding_state as enum (
  'age_gate',  -- DOB, 18+ confirmation, terms/privacy acceptance, guidelines shown
  'profile',   -- display name, home city, sports, languages (+ optional steps)
  'complete'
);

create type public.photo_review_status as enum ('pending', 'approved', 'rejected');

-- Private: never part of any profile projection.
create table public.account_private (
  user_id uuid primary key references auth.users (id) on delete cascade,
  date_of_birth date,
  adult_confirmed_at timestamptz,
  terms_version text,
  terms_accepted_at timestamptz,
  privacy_version text,
  privacy_accepted_at timestamptz,
  guidelines_version text,
  guidelines_shown_at timestamptz,
  account_state public.account_state not null default 'pending',
  -- Name from the sign-in provider (Apple sends it only on the first authorization).
  -- Only used to prefill the display name; never overwritten with null.
  provider_name text check (char_length(provider_name) <= 80),
  -- Optional onboarding steps the user chose to skip, so onboarding resumes correctly.
  skipped_steps text[] not null default '{}'
    check (skipped_steps <@ array['photos', 'about', 'countries_played']::text[]),
  deletion_requested_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- 18+ on the confirmation date (UTC).
  check (date_of_birth is null or adult_confirmed_at is null
    or date_of_birth <= ((adult_confirmed_at at time zone 'UTC')::date - interval '18 years')::date),
  -- An active account must have passed the age gate and accepted terms and privacy.
  check (account_state <> 'active' or (
    date_of_birth is not null and adult_confirmed_at is not null
    and terms_version is not null and privacy_version is not null and guidelines_version is not null))
);

create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  display_name text check (char_length(display_name) between 2 and 40),
  about text not null default '' check (char_length(about) <= 500),
  home_city_id text references public.cities (id),
  neighborhood text check (char_length(neighborhood) <= 60),
  home_country text check (home_country ~ '^[A-Z]{2}$'),
  pronouns text check (char_length(pronouns) <= 30),
  show_countries_played boolean not null default false,
  locale text not null default 'en' check (locale in ('en', 'ru')),
  onboarding_state public.onboarding_state not null default 'age_gate',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.profile_sports (
  user_id uuid not null references public.profiles (id) on delete cascade,
  sport_id text not null references public.sports (id),
  primary key (user_id, sport_id)
);

create table public.profile_languages (
  user_id uuid not null references public.profiles (id) on delete cascade,
  language_code text not null check (language_code ~ '^[a-z]{2,3}$'),
  primary key (user_id, language_code)
);

-- Self-reported and optional; not nationality or a verified passport.
create table public.profile_countries_played (
  user_id uuid not null references public.profiles (id) on delete cascade,
  country_code text not null check (country_code ~ '^[A-Z]{2}$'),
  primary key (user_id, country_code)
);

-- Upload, review and signed access belong to SC-03; SC-02 reads review status for readiness.
create table public.profile_photos (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles (id) on delete cascade,
  storage_key text not null,
  slot smallint not null check (slot between 1 and 3),
  review_status public.photo_review_status not null default 'pending',
  rejection_reason text check (char_length(rejection_reason) <= 300),
  created_at timestamptz not null default now(),
  unique (owner_id, slot)
);

-- Push tokens per app installation; registration is SC-09, sign-out unregisters (SC-02).
create table public.device_tokens (
  installation_id text primary key check (installation_id ~ '^[0-9A-Za-z-]{8,64}$'),
  owner_id uuid not null references auth.users (id) on delete cascade,
  platform text not null check (platform in ('ios', 'android')),
  token text not null check (char_length(token) <= 4096),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index device_tokens_owner on public.device_tokens (owner_id);

alter table public.account_private enable row level security;
alter table public.profiles enable row level security;
alter table public.profile_sports enable row level security;
alter table public.profile_languages enable row level security;
alter table public.profile_countries_played enable row level security;
alter table public.profile_photos enable row level security;
alter table public.device_tokens enable row level security;
revoke all on public.account_private, public.profiles, public.profile_sports,
  public.profile_languages, public.profile_countries_played, public.profile_photos,
  public.device_tokens
  from anon, authenticated;

-- Create the private account and an inactive profile for every new auth user.
create function public.handle_new_auth_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.account_private (user_id, provider_name)
  values (new.id, public.provider_name_from_metadata(new.raw_user_meta_data))
  on conflict (user_id) do nothing;

  insert into public.profiles (id) values (new.id)
  on conflict (id) do nothing;
  return new;
end;
$$;

-- Keep the provider name when a later sign-in (e.g. Apple) supplies none.
create function public.handle_auth_user_metadata()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  supplied text := public.provider_name_from_metadata(new.raw_user_meta_data);
begin
  if supplied is not null then
    update public.account_private
    set provider_name = supplied, updated_at = now()
    where user_id = new.id and provider_name is distinct from supplied;
  end if;
  return new;
end;
$$;

create function public.provider_name_from_metadata(metadata jsonb)
returns text
language sql
immutable
set search_path = ''
as $$
  select left(nullif(btrim(coalesce(
    metadata ->> 'full_name',
    metadata ->> 'name',
    nullif(btrim(concat_ws(' ', metadata ->> 'given_name', metadata ->> 'family_name')), '')
  )), ''), 80)
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_auth_user();

create trigger on_auth_user_metadata_updated
  after update of raw_user_meta_data on auth.users
  for each row execute function public.handle_auth_user_metadata();

revoke execute on function public.handle_new_auth_user(), public.handle_auth_user_metadata(),
  public.provider_name_from_metadata(jsonb)
  from public, anon, authenticated;
