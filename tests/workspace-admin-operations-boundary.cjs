const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const uid=n=>'00000000-0000-0000-0000-'+String(n).padStart(12,'0');
(async()=>{
  const db=await PGlite.create();
  try{
    await db.exec(`
      create role anon; create role authenticated; create role operation_owner;
      create schema auth; create schema budget_v2; create schema storage; create schema pras_private;
      create table pras_private.central_effective(member uuid,portal text,path text);
      create table storage.objects(bucket_id text not null,name text not null);
      create policy fixture_allow on storage.objects for all to authenticated using(true) with check(true);
      alter table storage.objects enable row level security;
      grant usage on schema storage to authenticated;
      grant select,insert,update,delete on storage.objects to authenticated;
      insert into storage.objects values ('supplier-pricing-quotes','quote-fixture'),('other-bucket','unrelated-fixture');
      create table budget_v2.members(user_id uuid primary key,active boolean,removed_at timestamptz,system_admin boolean,finance_admin boolean);
      create function auth.uid() returns uuid language sql stable as \$\$ select nullif(current_setting('test.actor',true),'')::uuid \$\$;
      create function auth.jwt() returns jsonb language sql stable as $$ select coalesce(nullif(current_setting('test.jwt',true),'')::jsonb,'{}') $$;
      create table auth.sessions(id uuid primary key,user_id uuid,not_after timestamptz);
      insert into budget_v2.members values ('${uid(1)}',true,null,true,false),('${uid(2)}',true,null,true,true),
        ('${uid(3)}',true,null,false,true),('${uid(4)}',true,null,false,false),('${uid(5)}',false,null,true,false);
      create table budget_v2.business_records(id integer primary key);
      create table budget_v2.grants(id integer primary key);
      create function public.budget_v2_can_manage_users() returns boolean language sql stable security definer set search_path='' as $$
        select exists(select from budget_v2.members where user_id=auth.uid() and active and (system_admin or finance_admin))
      $$;
      create function public.budget_v2_members() returns setof integer language sql stable security definer set search_path='' as $$
        select 10
      $$;
      create function public.budget_v2_set_member_access(p_target integer) returns void language sql security definer set search_path='' as $$
        insert into budget_v2.grants values(p_target)
      $$;
      create function public.budget_v2_save_portal_department_permissions(p_target integer) returns void language sql security definer set search_path='' as $$
        insert into budget_v2.grants values(p_target)
      $$;
      create function public.budget_v2_pricing_manage_permissions(p_target integer) returns void language sql security definer set search_path='' as $$
        insert into budget_v2.grants values(p_target)
      $$;
      create function public.budget_v2_pricing_issuer_permissions() returns jsonb language sql stable security definer set search_path='' as $$
        select jsonb_build_object('issuers',1)
      $$;
      create function public.project_budget_catalog() returns jsonb language sql stable security definer set search_path='' as \$\$
        select jsonb_build_object('safe',true) \$\$;
      create function public.project_budget_action(p_value integer,p_extra integer default 1)
        returns integer language plpgsql security definer set search_path='' as \$\$
        begin insert into budget_v2.business_records values(p_value+p_extra);return p_value+p_extra;end; \$\$;
      create function public.budget_v2_budget_dashboard_projects() returns setof integer language sql stable security definer set search_path='' as \$\$
        select 42 \$\$;
      create function public.budget_v2_pricing_get_report(p_value integer)
        returns table(report_id integer,title text) language sql stable security definer set search_path='' as \$\$
        select p_value,'Fixture'::text \$\$;
      create function public.budget_v2_pricing_list_members() returns jsonb language sql stable security definer set search_path='' as \$\$
        select jsonb_build_object('directory',true) \$\$;
      create function public.budget_v2_pras_native_bootstrap() returns jsonb language sql stable security definer set search_path='' as \$\$
        select jsonb_build_object('state','ready') \$\$;
      create function public.budget_v2_pras_admin_records() returns jsonb language sql stable security definer set search_path='' as \$\$
        select jsonb_build_object('register',true) \$\$;
      create function public.budget_v2_pras_native_payroll_processing_queue(p_company text) returns text language sql
        stable security definer set search_path='' as \$\$ select p_company \$\$;
      create function public.budget_v2_pras_record_payment_handoff(p_value integer) returns void language sql
        security definer set search_path='' as \$\$ insert into budget_v2.business_records values(p_value); \$\$;
      alter function public.budget_v2_pras_native_payroll_processing_queue(text) owner to operation_owner;
      grant usage on schema budget_v2 to operation_owner;
      revoke all on function public.project_budget_action(integer,integer) from public,anon;
      grant execute on function public.project_budget_action(integer,integer) to authenticated;
    `);
    const preflight=fs.readFileSync(path.join(__dirname,'..','supabase/tests/workspace_admin_operations_preflight.sql'),'utf8');
    await db.exec(preflight);
    await db.query('update budget_v2.members set active=false where user_id=$1',[uid(3)]);
    await assert.rejects(db.exec(preflight),{code:'55006'});
    await db.query('update budget_v2.members set active=true where user_id=$1',[uid(3)]);
    const oldOid=(await db.query("select 'public.project_budget_action(integer,integer)'::regprocedure::oid as oid")).rows[0].oid;
    assert.equal((await db.query("select to_regclass('auth.sessions') n")).rows[0].n,'auth.sessions');
    for(const migration of ['20261219011000_workspace_admin_operations_boundary.sql','20261219011100_workspace_central_admin_authority.sql'])
      await db.exec(fs.readFileSync(path.join(__dirname,'..','supabase/migrations',migration),'utf8'));
    for(const user of [1,2,3,4,5])await db.query("insert into auth.sessions values($1,$2,now()+interval '1 hour')",[uid(user+10),uid(user)]);

    assert.equal((await db.query("select 'public.project_budget_action(integer,integer)'::regprocedure::oid as oid")).rows[0].oid,oldOid);
    const who=async (user,{mfa=true,otherSession=false}={})=>{
      await db.exec('reset role');
      await db.query("select set_config('test.actor',$1,false),set_config('test.jwt',$2,false)",[uid(user),JSON.stringify({
        aal:mfa?'aal2':'aal1',session_id:uid((otherSession?3:user)+10),amr:[{method:mfa?'mfa/totp':'password'}]
      })]);
      await db.exec('set role authenticated');
    };
    const get=async q=>(await db.query(q)).rows[0].x;
    for (const n of [1,2]) {
      await who(n);
      const caps=await get('select public.budget_v2_workspace_access_mode() x');
      assert.equal(caps.system_admin,true);
      assert.equal(caps.admin_only,true);
      assert.equal(caps.can_operate,false);
      assert.equal(await get('select public.budget_v2_can_manage_users() x'),true);
      assert.equal(await get('select public.budget_v2_members() x'),10);
      assert.deepEqual(await get('select public.budget_v2_pricing_issuer_permissions() x'),{issuers:1});
      assert.equal(await get("select public.budget_v2_pras_native_bootstrap()->>'state' x"),'ready');
      assert.deepEqual(await get('select public.budget_v2_pras_admin_records() x'),{register:true});
      assert.deepEqual(await get('select public.budget_v2_pricing_list_members() x'),{directory:true});
      for(const sql of ['select public.project_budget_catalog()','select public.project_budget_action(30)',
        'select public.budget_v2_budget_dashboard_projects()','select * from public.budget_v2_pricing_get_report(1)',
        "select public.budget_v2_pras_native_payroll_processing_queue('A')",'select public.budget_v2_pras_record_payment_handoff(30)']){
        await assert.rejects(db.query(sql),{code:'42501'});
      }
      await assert.rejects(db.query('select workspace_operations_impl.project_budget_catalog()'),{code:'42501'});
      assert.deepEqual((await db.query("select name from storage.objects order by name")).rows,[{name:'unrelated-fixture'}]);
      await assert.rejects(db.query("insert into storage.objects values('supplier-pricing-quotes','blocked')"),{code:'42501'});
    }
    await who(1);
    for(const [action,target] of [['set_member_access',11],['save_portal_department_permissions',12],['pricing_manage_permissions',13]])
      await db.query('select public.budget_v2_'+action+'($1)',[target]);
    await who(1,{mfa:false});
    assert.equal(await get('select public.budget_v2_can_manage_users() x'),false);
    await assert.rejects(db.query('select public.budget_v2_set_member_access(20)'),{code:'42501'});
    await who(1,{otherSession:true});
    assert.equal(await get('select public.budget_v2_can_manage_users() x'),false);
    await assert.rejects(db.query('select public.budget_v2_members()'),{code:'42501'});
    await who(3);
    assert.equal((await get('select public.budget_v2_workspace_access_mode() x')).can_operate,true);
    assert.equal(await get('select public.budget_v2_can_manage_users() x'),false);
    for(const sql of ['select public.budget_v2_members()','select public.budget_v2_set_member_access(20)',
      'select public.budget_v2_save_portal_department_permissions(20)','select public.budget_v2_pricing_manage_permissions(20)',
      'select public.budget_v2_pricing_issuer_permissions()','select workspace_admin_impl.budget_v2_set_member_access(20)']){
      await assert.rejects(db.query(sql),{code:'42501'});
    }
    assert.deepEqual(await get('select public.project_budget_catalog() x'),{safe:true});
    assert.equal(await get('select public.project_budget_action(10) x'),11);
    assert.equal(await get('select public.budget_v2_budget_dashboard_projects() x'),42);
    assert.deepEqual((await db.query('select * from public.budget_v2_pricing_get_report(5)')).rows,[{report_id:5,title:'Fixture'}]);
    assert.equal(await get("select public.budget_v2_pras_native_payroll_processing_queue('A') x"),'A');
    await db.exec('select public.budget_v2_pras_record_payment_handoff(20)');
    assert.equal((await db.query("select name from storage.objects where bucket_id='supplier-pricing-quotes'")).rows[0].name,'quote-fixture');
    await db.query("insert into storage.objects values('supplier-pricing-quotes','finance-fixture')");
    await who(4);
    assert.equal((await get('select public.budget_v2_workspace_access_mode() x')).can_operate,true);
    assert.equal(await get('select public.project_budget_action(12,4) x'),16);
    await who(5);
    assert.equal((await get('select public.budget_v2_workspace_access_mode() x')).active,false);
    await assert.rejects(db.query('select public.project_budget_catalog()'),{code:'42501'});
    await db.exec('reset role');
    assert.deepEqual((await db.query('select id from budget_v2.business_records order by id')).rows,[{id:11},{id:16},{id:20}]);
    assert.deepEqual((await db.query('select id from budget_v2.grants order by id')).rows,[{id:11},{id:12},{id:13}]);
    assert.equal((await db.query("select has_function_privilege('anon','public.project_budget_action(integer,integer)','execute') allowed")).rows[0].allowed,false);
    console.log('PASS PostgreSQL strict admin/operations separation both ways, verified session MFA, existing Finance operations, ACL and quote isolation');
  }finally{await db.close();}
})().catch(err=>{console.error(err);process.exitCode=1;});
