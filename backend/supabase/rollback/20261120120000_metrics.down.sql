-- Reverts 20261120120000_metrics.sql. Nothing is stored by it.
drop function if exists public.api_admin_metrics(integer);
drop function if exists public.metrics_hours(interval);
drop function if exists public.metrics_test_account(uuid);
