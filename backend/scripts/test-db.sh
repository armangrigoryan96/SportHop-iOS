#!/usr/bin/env bash
# Applies all migrations to a throwaway local PostgreSQL (with a minimal Supabase stub)
# and runs the SQL tests. Needs Homebrew postgresql@17 (same major version as the cloud project)
# and postgis — no Docker, no cloud project.
set -euo pipefail
export LC_ALL=C LANG=C  # PostgreSQL refuses to start without a valid locale
export PATH="$(brew --prefix postgresql@17)/bin:$PATH"

root="$(cd "$(dirname "$0")/.." && pwd)"
supabase_dir="$root/supabase"
data_dir="$(mktemp -d /tmp/sporthop-pg.XXXXXX)"  # short path: Unix socket paths are limited
port="${PGTEST_PORT:-54329}"

cleanup() {
  pg_ctl -D "$data_dir" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$data_dir"
}
trap cleanup EXIT

initdb -D "$data_dir" -U postgres --auth=trust --locale=C --encoding=UTF8 >/dev/null
pg_ctl -D "$data_dir" -o "-p $port -k $data_dir" -l "$data_dir/log" -w start >/dev/null || { cat "$data_dir/log"; exit 1; }

run() { psql -X -q -t -v ON_ERROR_STOP=1 -h "$data_dir" -p "$port" -U postgres -d postgres "$@"; }

run -f "$supabase_dir/tests/local/supabase_stub.sql"
for migration in "$supabase_dir"/migrations/*.sql; do
  echo "migration $(basename "$migration")"
  run -f "$migration"
done

for test in "$supabase_dir"/tests/*_test.sql; do
  echo "test $(basename "$test")"
  run -f "$test" 2>&1 | sed 's/^psql:[^ ]* NOTICE:  /  /'
done
# SC-06: twenty approvals for one remaining place, in parallel sessions.
echo "test sc06 concurrent approvals"
concurrency="$supabase_dir/tests/concurrency"
run -f "$concurrency/sc06_setup.sql"
answers="$data_dir/answers"
for n in $(seq 1 20); do
  run -v target="race$n@sc06.test" -f "$concurrency/sc06_approve.sql" >"$answers.$n" &
done
wait
full=$(cat "$answers".* | grep -c EVENT_FULL || true)
accepted=$(cat "$answers".* | grep -c accepted || true)
if [ "$accepted" != 1 ] || [ "$full" != 19 ]; then
  echo "FAILED: $accepted accepted, $full EVENT_FULL (want 1 and 19)"; exit 1
fi
run -f "$concurrency/sc06_check.sql" 2>&1 | sed 's/^psql:[^ ]* NOTICE:  /  /'

echo "all database tests passed"
