-- Ticket 17: support contact. The address lives on the server so it can change without an app
-- release; /v1/config returns it as `support_email`. The current value is temporary until the
-- employer gives the real support address.

create table public.app_settings (
  key text primary key,
  value text not null
);

alter table public.app_settings enable row level security;
revoke all on public.app_settings from anon, authenticated;

insert into public.app_settings (key, value) values ('support_email', 'maratgrigoryan4@gmail.com');

-- GET /v1/config (public): same as before plus support_email.
create or replace function public.api_config()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object('data', jsonb_build_object(
    'cities', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id, 'names', c.names, 'country_code', c.country_code, 'timezone', c.timezone,
        'currency', c.currency, 'location', jsonb_build_object('lat', c.lat, 'lng', c.lng),
        'browsing_enabled', c.browsing_enabled, 'publishing_enabled', c.publishing_enabled)
        order by c.sort_order, c.id)
      from public.cities c where c.is_active), '[]'::jsonb),
    'sports', coalesce((
      select jsonb_agg(jsonb_build_object('id', s.id, 'names', s.names) order by s.sort_order, s.id)
      from public.sports s where s.is_active), '[]'::jsonb),
    'supported_ui_languages', '["en", "ru"]'::jsonb,
    'feature_flags', coalesce((select jsonb_object_agg(f.name, f.enabled) from public.feature_flags f), '{}'::jsonb),
    'legal_documents', coalesce((
      select jsonb_object_agg(d.kind, jsonb_build_object('version', d.version, 'url', d.url))
      from public.legal_documents d where d.is_current), '{}'::jsonb),
    'support_email', (select a.value from public.app_settings a where a.key = 'support_email')
  ))
$$;
