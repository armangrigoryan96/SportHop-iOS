-- SC-01 shared entities: venues, events, memberships, payment coordination, chat, notifications,
-- outbox, safety/moderation and operational records. Deny-by-default like the rest of the schema:
-- RLS is on and clients have no table privileges; later tickets add command functions.
-- No real people or events are seeded.

create extension if not exists postgis schema extensions;

create type public.venue_source as enum ('manual', 'admin');
create type public.event_status as enum ('draft', 'published', 'completed', 'cancelled');
create type public.moderation_visibility as enum ('visible', 'hidden');
create type public.payment_mode as enum ('free', 'pay_at_venue', 'pay_organizer');
create type public.booking_status as enum ('not_needed', 'not_yet_reserved', 'host_reserved');
create type public.external_group_type as enum ('telegram', 'whatsapp');
create type public.membership_role as enum ('host', 'participant');
create type public.membership_status as enum (
  'pending', 'waitlisted', 'accepted', 'declined', 'removed', 'left', 'expired');
create type public.attendance_status as enum ('unknown', 'attended', 'no_show');
create type public.payment_status as enum ('unconfirmed', 'participant_reported', 'host_confirmed');
create type public.message_kind as enum ('user', 'system');
create type public.outbox_state as enum ('pending', 'processing', 'sent', 'failed');
create type public.report_target as enum ('user', 'event', 'message', 'photo');
create type public.report_reason as enum (
  'spam', 'harassment', 'inappropriate_content', 'misleading_event', 'payment_dispute', 'other');
create type public.report_state as enum ('open', 'in_review', 'closed');
create type public.staff_role as enum ('moderator', 'admin');
create type public.deletion_state as enum ('pending', 'processing', 'done', 'failed');

-- Coordinates are a venue's location, never a person's live location.
create table public.venues (
  id uuid primary key default gen_random_uuid(),
  city_id text not null references public.cities (id),
  name text not null check (char_length(name) between 1 and 120),
  address text not null check (char_length(address) between 1 and 300),
  location extensions.geography(Point, 4326) not null,
  source public.venue_source not null default 'manual',
  created_by uuid references public.profiles (id) on delete set null,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
create index venues_city on public.venues (city_id) where is_active;
create index venues_location on public.venues using gist (location);

-- Drafts may be incomplete, so required fields are enforced from publication on.
-- host_id restricts deletion: the deletion worker (SC-10) resolves hosted events first.
create table public.events (
  id uuid primary key default gen_random_uuid(),
  host_id uuid not null references public.profiles (id) on delete restrict,
  title text check (char_length(title) between 5 and 80),
  description text check (char_length(description) between 20 and 2000),
  sport_id text references public.sports (id),
  city_id text references public.cities (id),
  venue_id uuid references public.venues (id) on delete set null,
  venue_name text check (char_length(venue_name) between 1 and 120),
  venue_address text check (char_length(venue_address) between 1 and 300),
  location extensions.geography(Point, 4326),
  start_at timestamptz,
  end_at timestamptz,
  timezone text,
  capacity smallint not null default 2 check (capacity between 2 and 50),
  beginner_friendly boolean not null default false,
  event_languages text[] not null default '{}'
    check (cardinality(event_languages) <= 5
      and array_to_string(event_languages, ',') ~ '^([a-z]{2,3}(,[a-z]{2,3})*)?$'),
  equipment_notes text not null default '' check (char_length(equipment_notes) <= 300),
  price_minor integer not null default 0 check (price_minor >= 0),
  currency text check (currency ~ '^[A-Z]{3}$'),
  payment_mode public.payment_mode not null default 'free',
  booking_status public.booking_status not null default 'not_needed',
  cancellation_note text not null default '' check (char_length(cancellation_note) <= 500),
  waitlist_enabled boolean not null default false,
  status public.event_status not null default 'draft',
  moderation_visibility public.moderation_visibility not null default 'visible',
  version integer not null default 1 check (version >= 1),
  published_at timestamptz,
  cancelled_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (status = 'draft' or (
    title is not null and description is not null and sport_id is not null and city_id is not null
    and venue_name is not null and location is not null and start_at is not null and end_at is not null
    and timezone is not null and currency is not null and cardinality(event_languages) >= 1
    and end_at between start_at + interval '15 minutes' and start_at + interval '12 hours'
    and ((payment_mode = 'free' and price_minor = 0) or (payment_mode <> 'free' and price_minor > 0)))),
  check (status <> 'cancelled' or cancelled_at is not null)
);
create index events_location on public.events using gist (location);
create index events_start on public.events (start_at);
create index events_city_status_start on public.events (city_id, status, start_at);
create index events_status on public.events (status);
create index events_host on public.events (host_id);

-- Separate from the public event payload. Hostnames are exact, so lookalikes, other subdomains
-- and embedded credentials don't match. Never store card details, banking logins or receipts.
create table public.event_private (
  event_id uuid primary key references public.events (id) on delete cascade,
  payment_instructions text not null default '' check (char_length(payment_instructions) <= 1000),
  external_group_type public.external_group_type,
  external_group_url text,
  updated_at timestamptz not null default now(),
  check (
    (external_group_type is null and external_group_url is null)
    or (external_group_type = 'telegram' and external_group_url ~ '^https://t\.me/[A-Za-z0-9_+/-]+$')
    or (external_group_type = 'whatsapp' and external_group_url ~ '^https://chat\.whatsapp\.com/[A-Za-z0-9_-]+$'))
);

create table public.event_memberships (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  role public.membership_role not null default 'participant',
  status public.membership_status not null default 'pending',
  request_note text not null default '' check (char_length(request_note) <= 300),
  attendance public.attendance_status not null default 'unknown',
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  unique (event_id, user_id),
  check (role <> 'host' or status = 'accepted')
);
create unique index event_memberships_one_host on public.event_memberships (event_id) where role = 'host';
create index event_memberships_event_status on public.event_memberships (event_id, status);
create index event_memberships_user_status on public.event_memberships (user_id, status);

-- Coordination records, not a ledger of bank transactions.
create table public.payment_records (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events (id) on delete cascade,
  participant_id uuid not null references public.profiles (id) on delete cascade,
  status public.payment_status not null default 'unconfirmed',
  updated_by uuid references public.profiles (id) on delete set null,
  updated_at timestamptz not null default now(),
  unique (event_id, participant_id)
);

-- A removed message becomes a tombstone. System updates have no author.
create table public.messages (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events (id) on delete cascade,
  author_id uuid references public.profiles (id) on delete set null,
  kind public.message_kind not null default 'user',
  body text check (char_length(body) between 1 and 2000),
  sequence bigint generated always as identity,
  client_message_id uuid,
  created_at timestamptz not null default now(),
  removed_at timestamptz,
  unique (author_id, client_message_id),
  check ((removed_at is null) = (body is not null))
);
create index messages_event_sequence on public.messages (event_id, sequence);

-- No public read receipts: nothing exposes another member's position.
create table public.chat_reads (
  event_id uuid not null references public.events (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  last_read_sequence bigint not null default 0,
  muted boolean not null default false,
  primary key (event_id, user_id)
);

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles (id) on delete cascade,
  event_id uuid references public.events (id) on delete cascade,
  type text not null check (type ~ '^[a-z0-9_]{2,60}$'),
  created_at timestamptz not null default now(),
  read_at timestamptz
);
create index notifications_owner_created on public.notifications (owner_id, created_at desc, id);

create table public.outbox (
  id uuid primary key default gen_random_uuid(),
  dedupe_key text not null unique check (char_length(dedupe_key) between 1 and 200),
  kind text not null check (kind ~ '^[a-z0-9_]{2,60}$'),
  payload jsonb not null default '{}' check (jsonb_typeof(payload) = 'object'),
  state public.outbox_state not null default 'pending',
  due_at timestamptz not null default now(),
  attempts integer not null default 0 check (attempts >= 0),
  last_error text check (char_length(last_error) <= 1000),
  created_at timestamptz not null default now()
);
create index outbox_due on public.outbox (due_at) where state in ('pending', 'failed');

create table public.blocks (
  blocker_id uuid not null references public.profiles (id) on delete cascade,
  blocked_id uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);
create index blocks_blocked on public.blocks (blocked_id);

create table public.reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid references public.profiles (id) on delete set null,
  target_type public.report_target not null,
  target_id uuid not null,
  reason public.report_reason not null,
  explanation text not null default '' check (char_length(explanation) <= 1000),
  evidence_ref text check (char_length(evidence_ref) <= 500),
  state public.report_state not null default 'open',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index reports_state_created on public.reports (state, created_at);
create index reports_reporter on public.reports (reporter_id);

-- Roles are granted by operators only; no function or client path can assign one.
create table public.staff_roles (
  user_id uuid primary key references auth.users (id) on delete cascade,
  role public.staff_role not null,
  granted_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);

create table public.moderation_actions (
  id uuid primary key default gen_random_uuid(),
  report_id uuid references public.reports (id) on delete set null,
  moderator_id uuid references auth.users (id) on delete set null,
  action text not null check (action ~ '^[a-z0-9_]{2,60}$'),
  target_type public.report_target not null,
  target_id uuid not null,
  reason text not null default '' check (char_length(reason) <= 1000),
  created_at timestamptz not null default now()
);
create index moderation_actions_report on public.moderation_actions (report_id);

-- Minimal operational record: identifiers only, never message bodies or secrets.
create table public.audit_logs (
  id uuid primary key default gen_random_uuid(),
  actor_id uuid references auth.users (id) on delete set null,
  action text not null check (action ~ '^[a-z0-9_.]{2,80}$'),
  target_type text not null check (char_length(target_type) <= 40),
  target_id uuid,
  created_at timestamptz not null default now()
);
create index audit_logs_target on public.audit_logs (target_type, target_id);

-- Outlives the auth user it removes, so there is no foreign key.
create table public.deletion_jobs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  state public.deletion_state not null default 'pending',
  attempts integer not null default 0 check (attempts >= 0),
  last_error text check (char_length(last_error) <= 1000),
  requested_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz
);
create unique index deletion_jobs_one_open on public.deletion_jobs (user_id) where state <> 'done';

alter table public.venues enable row level security;
alter table public.events enable row level security;
alter table public.event_private enable row level security;
alter table public.event_memberships enable row level security;
alter table public.payment_records enable row level security;
alter table public.messages enable row level security;
alter table public.chat_reads enable row level security;
alter table public.notifications enable row level security;
alter table public.outbox enable row level security;
alter table public.blocks enable row level security;
alter table public.reports enable row level security;
alter table public.staff_roles enable row level security;
alter table public.moderation_actions enable row level security;
alter table public.audit_logs enable row level security;
alter table public.deletion_jobs enable row level security;
revoke all on public.venues, public.events, public.event_private, public.event_memberships,
  public.payment_records, public.messages, public.chat_reads, public.notifications, public.outbox,
  public.blocks, public.reports, public.staff_roles, public.moderation_actions, public.audit_logs,
  public.deletion_jobs
  from anon, authenticated;
