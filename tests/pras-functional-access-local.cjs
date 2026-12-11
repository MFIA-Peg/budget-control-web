const { PGlite } = require('@electric-sql/pglite');
const fs = require('node:fs');
const path = require('node:path');
const schema = `
create role anon;
create role authenticated;
create schema auth;
create schema budget_v2;
create schema pras_private;
create table auth.users(id uuid primary key,email text not null);
create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
create table budget_v2.members(user_id uuid primary key,display_name text,active boolean default true,system_admin boolean default false,removed_at timestamptz);
create table budget_v2.pras_portal_access(user_id uuid primary key);
create table budget_v2.departments(id bigint primary key,name text);
create table budget_v2.projects(id bigint primary key,department_id bigint,name text);
create table budget_v2.project_departments(project_id bigint,department_id bigint);
create table pras_private.companies(id uuid primary key,code text,name text,executive_approval_enabled boolean default false);
create table pras_private.cost_centers(id uuid primary key,company_id uuid,department_id bigint,department_name text,code text,name text);
create table pras_private.requester_departments(user_id uuid,company_id uuid,department_id bigint);
create table pras_private.project_cost_centers(project_id bigint,cost_center_id uuid,active boolean);
create table pras_private.payment_drafts(
 id uuid primary key,cost_center_id uuid,created_by uuid,purpose text,currency text,amount numeric,due_date date,
 version integer default 1,created_at timestamptz default now(),updated_at timestamptz default now(),beneficiary_id uuid,
 payment_method text,bank_account_id uuid,project_id bigint,project_name text,third_party_original_id uuid,third_party_reason text,third_party_document_id uuid);
create table pras_private.payment_request_submissions(draft_id uuid primary key,company_id uuid,reference text,status text,
 review_note text,executive_approval_required boolean,fx_total_sar numeric,covered_liquidity_sar numeric,treasury_account_id uuid,
 finance_by uuid,funding_selected_by uuid,bank_confirmed_at timestamptz,treasury_handoff_at timestamptz,scheduled_payment_on date);
create table pras_private.payment_executions(draft_id uuid,executed_on date,payment_reference text,amount_sar numeric);
create table pras_private.beneficiaries(id uuid,company_id uuid,name text,beneficiary_no bigint,status text,payment_hold boolean,document_expiry date);
create table pras_private.beneficiary_bank_accounts(id uuid,bank_name text,last_four text,status text,currency text);
create table pras_private.beneficiary_review_roles(company_id uuid,user_id uuid,role_code text);
create function pras_private.payment_backup_submitter(uuid) returns boolean language sql stable as $$select false$$;
create function pras_private.payment_backup_company(uuid) returns boolean language sql stable as $$select false$$;
create function pras_private.payment_execution_actor(uuid,uuid,pras_private.payment_request_submissions) returns boolean language sql stable as $$select true$$;
create function pras_private.payment_executive_independent(uuid,uuid,pras_private.payment_request_submissions) returns boolean language sql stable as $$select true$$;
create function public.budget_v2_pras_access() returns boolean language sql stable as $$
  select exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null
    and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id)))$$;
create function pras_private.admin_state() returns text language sql stable as $$
 select case when not public.budget_v2_pras_access() then 'denied' when exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.system_admin)
 then 'ready' else 'landing' end$$;
create function pras_private.review_mfa_ok() returns boolean language sql stable as $$select true$$;
create function pras_private.recent_review_totp() returns boolean language sql stable as $$select true$$;
create function pras_private.require_admin() returns void language plpgsql stable as $$
 begin if pras_private.admin_state()<>'ready' then raise exception 'System Administrator required' using errcode='42501'; end if;end$$;
create function pras_private.require_requester() returns void language plpgsql stable as $$
 begin if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not pras_private.requester_scope(null,null)
   then raise exception 'Verified payment requester access is required' using errcode='42501';end if;end$$;
create function pras_private.requester_center(p_center uuid) returns boolean language sql stable as $$
 select exists(select 1 from pras_private.cost_centers cc join budget_v2.departments d on d.id=cc.department_id
  where cc.id=p_center and pras_private.requester_scope(cc.company_id,cc.department_id))$$;
create function pras_private.payment_project_name(p_project bigint,p_center uuid) returns text language plpgsql stable as $$
 declare label text;begin if p_project is null then return null; end if;
 select p.name into label from budget_v2.projects p join pras_private.project_cost_centers pc on pc.project_id=p.id
 where p.id=p_project and pc.cost_center_id=p_center and pc.active;
 if not found then raise exception 'Select a project linked to the cost center' using errcode='22023';end if;
 return label; end;$$;`;
(async()=>{
 const db=await PGlite.create();
 try{
  await db.exec('set check_function_bodies=off;'+schema);
  await db.exec(fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261210164400_pras_functional_access.sql'),'utf8'));
  await db.exec(fs.readFileSync(path.join(__dirname,'pras-functional-access-fixtures.sql'),'utf8'));
  console.log('PASS local PostgreSQL functional roles, action and project scope tests');
 }catch(error){
  console.error(error.message,'SQLSTATE',error.code,'where',error.where,'position',error.position);
  process.exitCode=1;
 }finally{await db.close();}
})();
