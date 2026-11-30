-- Demo events for the Dev project, so Discover has something to show until hosts can create
-- events (SC-05). Never run on Staging or Prod. Re-running replaces the previous demo data and
-- moves the events forward to the coming days.
--   psql "$DEV_DB_URL" -f backend/scripts/seed-dev-events.sql
\set ON_ERROR_STOP on
begin;

delete from public.events where host_id in (select id from auth.users where email like '%@demo.sporthop.test');
delete from auth.users where email like '%@demo.sporthop.test';

insert into auth.users (id, email)
select gen_random_uuid(), name || '@demo.sporthop.test'
from unnest(array['nino', 'giorgi', 'aram', 'ani', 'lena', 'tom']) name;

update public.account_private set account_state = 'active', date_of_birth = '1992-05-01', adult_confirmed_at = now(),
  terms_version = public.current_legal_version('terms'), privacy_version = public.current_legal_version('privacy'),
  guidelines_version = public.current_legal_version('guidelines'), guidelines_shown_at = now()
where user_id in (select id from auth.users where email like '%@demo.sporthop.test');
update public.profiles p set display_name = initcap(split_part(u.email, '@', 1)) || ' (demo)',
  home_city_id = case when split_part(u.email, '@', 1) in ('aram', 'ani') then 'yerevan' else 'tbilisi' end,
  about = 'Demo account for testing Discover.', onboarding_state = 'complete'
from auth.users u where p.id = u.id and u.email like '%@demo.sporthop.test';
insert into public.profile_sports select id, 'football' from auth.users where email like '%@demo.sporthop.test';
insert into public.profile_languages select id, 'en' from auth.users where email like '%@demo.sporthop.test';

-- People (ticket 14): Aram is in Yerevan now, Ani arrives in 5 days, Nino is in Tbilisi. A listed
-- member needs an approved photo; these keys have no file, so the app shows initials.
update public.profiles p set people_visible = true, people_city_id = p.home_city_id, people_listed_at = now(),
  people_from = case when split_part(u.email, '@', 1) = 'ani' then current_date + 5 end,
  people_until = case when split_part(u.email, '@', 1) = 'aram' then current_date + 14 end
from auth.users u where p.id = u.id and u.email in ('aram@demo.sporthop.test', 'ani@demo.sporthop.test', 'nino@demo.sporthop.test');
update public.profile_sports s set skill_level = 'intermediate'
from auth.users u where s.user_id = u.id and u.email in ('aram@demo.sporthop.test', 'nino@demo.sporthop.test');
-- No photos: a photo is optional (ticket 19), and a row without a file would load forever.
delete from public.profile_photos ph using auth.users u
where ph.owner_id = u.id and ph.storage_key like 'demo/%'
  and u.email in ('aram@demo.sporthop.test', 'ani@demo.sporthop.test', 'nino@demo.sporthop.test');

-- host, sport, title, days ahead, hour (venue-local), capacity, beginner, price minor, languages,
-- venue, address, lng, lat, waitlist, extra accepted members
create temp table demo (host text, sport text, title text, days int, hour int, cap int, beginner boolean,
  price int, langs text[], venue text, address text, lng float8, lat float8, waitlist boolean, joined text[]);
insert into demo values
  ('nino', 'football', 'Friendly 5-a-side after work', 1, 19, 10, true, 0, '{en,ru}', 'Vake Park pitch', 'Chavchavadze Ave, Vake Park', 44.7525, 41.7090, false, '{lena,tom}'),
  ('giorgi', 'tennis', 'Doubles at Mtatsminda', 1, 10, 4, false, 2500, '{en}', 'Mtatsminda courts', 'Mtatsminda Park', 44.7870, 41.6945, false, '{}'),
  ('nino', 'volleyball', 'Beach volleyball on the lake', 2, 17, 12, true, 0, '{en,ka}', 'Lisi Lake beach court', 'Lisi Lake', 44.7470, 41.7445, true, '{lena}'),
  ('lena', 'basketball', 'Pickup basketball, all levels', 2, 20, 2, false, 0, '{en,ru}', 'Vere Park court', 'Vere Park', 44.7810, 41.7120, false, '{tom}'),
  ('giorgi', 'padel', 'Padel for beginners', 3, 18, 4, true, 3000, '{en,ru}', 'Saburtalo padel club', 'Pekini Ave 10', 44.7650, 41.7260, true, '{nino,tom,lena}'),
  ('tom', 'football', 'Sunday morning football', 4, 9, 14, false, 1000, '{en}', 'Dinamo training ground', 'Tsereteli Ave', 44.7900, 41.7300, false, '{}'),
  ('nino', 'badminton', 'Badminton evening', 5, 19, 6, true, 0, '{en,ru}', 'Sports hall Didube', 'Didube, Akaki Tsereteli Ave', 44.7840, 41.7400, false, '{giorgi}'),
  ('lena', 'football', 'Late night futsal', 6, 21, 10, false, 1500, '{ru}', 'Gldani futsal hall', 'Gldani district', 44.8170, 41.7900, false, '{}'),
  ('giorgi', 'tennis', 'Morning tennis rally', 10, 8, 2, true, 0, '{en}', 'Vake tennis club', 'Vake', 44.7480, 41.7060, false, '{}'),
  ('aram', 'football', 'Yerevan Saturday football', 2, 11, 12, true, 0, '{en,hy,ru}', 'Victory Park pitch', 'Victory Park', 44.5240, 40.1980, false, '{ani}'),
  ('ani', 'volleyball', 'Volleyball at the Cascade', 3, 18, 10, false, 2000, '{en,hy}', 'Cascade court', 'Tamanyan St', 44.5150, 40.1910, false, '{}');

with ins as (
  insert into public.events (host_id, title, description, sport_id, city_id, venue_name, venue_address, location,
    start_at, end_at, timezone, capacity, beginner_friendly, event_languages, equipment_notes, price_minor,
    currency, payment_mode, booking_status, cancellation_note, waitlist_enabled, status, published_at)
  select h.id, d.title, d.title || '. Demo event to try Discover: nothing really happens here.', d.sport,
    p.home_city_id, d.venue, d.address, extensions.st_setsrid(extensions.st_makepoint(d.lng, d.lat), 4326),
    ((((now() at time zone c.timezone)::date + d.days) + make_time(d.hour, 0, 0)) at time zone c.timezone),
    ((((now() at time zone c.timezone)::date + d.days) + make_time(d.hour + 2, 0, 0)) at time zone c.timezone),
    c.timezone, d.cap, d.beginner, d.langs, case when d.sport in ('tennis', 'padel', 'badminton') then 'Bring a racket' else '' end,
    d.price, c.currency, case when d.price = 0 then 'free' else 'pay_at_venue' end::public.payment_mode,
    case when d.price = 0 then 'not_needed' else 'host_reserved' end::public.booking_status,
    case when d.price = 0 then '' else 'Tell the host a day before if you cannot come.' end,
    d.waitlist, 'published', now()
  from demo d
  join auth.users h on h.email = d.host || '@demo.sporthop.test'
  join public.profiles p on p.id = h.id
  join public.cities c on c.id = p.home_city_id
  returning id, host_id, title)
insert into public.event_memberships (event_id, user_id, role, status, decided_at)
select ins.id, ins.host_id, 'host'::public.membership_role, 'accepted'::public.membership_status, now() from ins
union all
select ins.id, u.id, 'participant', 'accepted', now()
from ins join demo d on d.title = ins.title, unnest(d.joined) j
join auth.users u on u.email = j || '@demo.sporthop.test';

select title, start_at, capacity, public.event_accepted_count(id) accepted from public.events
where host_id in (select id from auth.users where email like '%@demo.sporthop.test') order by start_at;

commit;
