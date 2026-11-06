-- SC-01 first-party funnel analytics. Allowlisted columns only: no free-form properties,
-- so biographies, chat, payment instructions, DOB, email or coordinates cannot be stored.

create table public.analytics_events (
  id bigint generated always as identity primary key,
  event_name text not null check (event_name ~ '^[a-z][a-z0-9_]{1,59}$'),
  -- Pseudonymous: taken from the session on the server, never from the request body.
  account_id uuid references auth.users (id) on delete set null,
  city_id text check (char_length(city_id) <= 40),
  sport_id text check (char_length(sport_id) <= 40),
  event_id uuid,
  app_version text not null check (char_length(app_version) <= 20),
  platform text not null check (platform in ('ios', 'android', 'web')),
  client_timestamp timestamptz not null,
  received_at timestamptz not null default now()
);
create index analytics_events_received_at on public.analytics_events (received_at);

alter table public.analytics_events enable row level security;
revoke all on public.analytics_events from anon, authenticated;
