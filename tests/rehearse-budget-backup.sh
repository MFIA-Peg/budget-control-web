#!/usr/bin/env bash
set -euo pipefail
if [[ "${GITHUB_ACTIONS:-}" != true || -z "${RUNNER_TEMP:-}" ]]; then
  echo 'Run this rehearsal in the disposable GitHub Actions environment.' >&2
  exit 1
fi

container=supabase_db_budget-prelaunch
source_db=postgres
restored_db=budget_restore_rehearsal
archive="$RUNNER_TEMP/budget-restore-rehearsal.dump"

sql() {
  local database="$1"
  shift
  docker exec -i "$container" psql -X -U postgres -d "$database" -v ON_ERROR_STOP=1 -Aqt "$@"
}

fixture="$(sql "$source_db" -c "select count(*) from budget_v2.orders where order_number in ('PO-OPS','PO-SVC','PO-JOINT')")"
if [[ "$fixture" != 3 ]]; then
  echo 'Expected synthetic order fixtures were not found on the disposable database.' >&2
  exit 1
fi

sql "$source_db" <<'SQL'
insert into project_budget_live.events (budget_id,version,action,actor,snapshot)
select id,version,'save',created_by,jsonb_build_object('source','restore-rehearsal')
from project_budget_live.budgets where source_order_id=11;
insert into project_budget_live.detail_keys (budget_id,key)
select id,'restore-rehearsal-detail'
from project_budget_live.budgets where source_order_id=11;
SQL

snapshot() {
  sql "$1" <<'SQL'
select jsonb_build_object(
  'data', md5(jsonb_build_object(
    'budgets', (select jsonb_agg(to_jsonb(b) order by id) from project_budget_live.budgets b),
    'orders', (select jsonb_agg(to_jsonb(o) order by id) from budget_v2.orders o),
    'members', (select jsonb_agg(to_jsonb(m) order by user_id) from budget_v2.members m),
    'permissions', (select jsonb_agg(to_jsonb(p) order by user_id, portal_code, department_id)
                    from budget_v2.portal_department_permissions p),
    'events', (select jsonb_agg(to_jsonb(e) order by id) from project_budget_live.events e),
    'detail_keys', (select jsonb_agg(to_jsonb(d) order by budget_id, key) from project_budget_live.detail_keys d)
  )::text),
  'protected_tables', (
    select jsonb_agg(jsonb_build_object(
      'table', c.relname,
      'rls_enabled', c.relrowsecurity,
      'anon_select', has_table_privilege('anon',c.oid,'select'),
      'authenticated_select', has_table_privilege('authenticated',c.oid,'select')
    ) order by c.relname)
    from pg_class c join pg_namespace n on n.oid=c.relnamespace
    where n.nspname='project_budget_live' and c.relkind='r'
  ),
  'foreign_keys', (select count(*) from pg_constraint
                  where connamespace='project_budget_live'::regnamespace and contype='f')
);
SQL
}

before="$(snapshot "$source_db")"
docker exec "$container" pg_dump -U postgres -d "$source_db" \
  --format=custom --schema=budget_v2 --schema=project_budget_live > "$archive"
test -s "$archive"
docker exec "$container" createdb -U postgres --template=template0 "$restored_db"
sql "$restored_db" <<'SQL'
create schema auth;
create function auth.uid() returns uuid language sql stable as 'select null::uuid';
SQL
docker exec -i "$container" pg_restore -U postgres -d "$restored_db" \
  --exit-on-error --single-transaction < "$archive"

after="$(snapshot "$restored_db")"
if [[ "$before" != "$after" ]]; then
  echo 'Restored data, RLS, grants or foreign keys differ from the source fixture.' >&2
  exit 1
fi
sql "$restored_db" -c "
 select (select count(*) from project_budget_live.budgets) = 3
    and (select count(*) from budget_v2.orders) = 3
    and (select count(*) from budget_v2.portal_department_permissions) = 2
    and (select count(*) from project_budget_live.events) = 1
    and (select count(*) from project_budget_live.detail_keys) = 1
    and not exists (
      select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace
      where n.nspname='project_budget_live' and c.relkind='r'
      and (not c.relrowsecurity or has_table_privilege('anon',c.oid,'select')
                               or has_table_privilege('authenticated',c.oid,'select'))
    );
" | grep -qx t
printf '%s\n' 'Backup restore: 3 budgets, 3 orders, 2 department grants, 1 audit event and 1 detail key matched.' \
  'Backup restore: RLS, direct table restrictions and foreign keys matched in a separate PostgreSQL database.'
