import {PGlite} from '@electric-sql/pglite';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
const db=await PGlite.create();
await db.exec(`
 create role anon; create role authenticated;
 create schema budget_v2; create schema auth;
 create table auth.users(id uuid primary key,email text,email_confirmed_at timestamptz default now());
 create table budget_v2.members(user_id uuid primary key,active bool default true,removed_at timestamptz,
   system_admin bool default false,finance_admin bool default false,project_manager bool default false,role_code text default 'restricted');
 create table budget_v2.pricing_members(user_id uuid primary key,active bool,can_enter bool,can_read bool,can_review bool,can_add bool,can_edit bool,can_delete bool,can_approve bool);
 create table budget_v2.portal_department_permissions(user_id uuid,portal_code text,department_id bigint,role_code text,
   can_view bool,can_review bool,can_add bool,can_edit bool,can_delete bool,can_final_approve bool,updated_at timestamptz);
 create table budget_v2.pras_grants(user_id uuid primary key);
 create function public.budget_v2_can_manage_users() returns boolean language sql stable
  as $$ select current_setting('test.admin',true)='yes' $$;
 create function public.budget_v2_set_pras_portal_access(id uuid,enabled bool) returns void language plpgsql as $$
 begin
   if enabled then insert into budget_v2.pras_grants values(id) on conflict do nothing;
   else delete from budget_v2.pras_grants where user_id=id; end if;
 end; $$;
 create function public.budget_v2_pricing_manage_permissions(text,bool,bool,bool,bool,bool,bool,bool,bool) returns void language sql
  as $$ update budget_v2.pricing_members set active=$2 where user_id=(select id from auth.users where email=$1) $$;
 create function public.budget_v2_save_pricing_user_permissions(text,bool,bool,bool,bool,bool,bool,bool,bool,jsonb) returns void language sql
  as $$ insert into budget_v2.pricing_members values ((select id from auth.users where email=$1),$2,$3,$4,$5,$6,$7,$8,$9)
  on conflict(user_id) do update set active=excluded.active,can_read=excluded.can_read $$;
`);
await db.exec(readFileSync(new URL('../supabase/migrations/20261214195000_portal_only_user_choices.sql',import.meta.url),'utf8'));
const id='10000000-0000-4000-8000-000000000001';
await db.query("insert into auth.users(id,email) values($1,'fixture@example.invalid')",[id]);
await db.query("insert into budget_v2.members(user_id) values($1)",[id]);
const save=(budget,pricing,pras)=>db.query('select public.budget_v2_set_user_portal_choices($1,$2,$3,$4)',[id,budget,pricing,pras]);
await assert.rejects(save(null,null,true),{code:'42501'});
await db.exec("set test.admin='yes'");
await assert.rejects(save(true,null,true),/department permissions first/);
assert.equal((await db.query('select count(*)::int as n from budget_v2.pras_grants')).rows[0].n,0);
await db.query("insert into budget_v2.portal_department_permissions(user_id,portal_code,department_id,role_code,can_view) values($1,'budget',1,'reviewer',true),($1,'supplier_pricing',1,'report_viewer',true)",[id]);
await save(true,true,true);
assert.equal((await db.query('select role_code from budget_v2.members')).rows[0].role_code,'reviewer');
assert.equal((await db.query('select active from budget_v2.pricing_members')).rows[0].active,true);
await save(false,false,null);
assert.equal((await db.query('select count(*)::int as n from budget_v2.portal_department_permissions')).rows[0].n,2);
assert.equal((await db.query('select count(*)::int as n from budget_v2.pras_grants')).rows[0].n,1);
assert.equal((await db.query('select can_read from budget_v2.pricing_members')).rows[0].can_read,true);
console.log('PASS portal-only updates preserve department permissions and enforce administrator access');
await db.close();
