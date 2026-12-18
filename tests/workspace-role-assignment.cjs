'use strict';
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const id=i=>'00000000-0000-4000-8000-00000000000'+i;
(async()=>{
 const db=new PGlite();
 try{
  await db.exec(`
    create role anon; create role authenticated;
    create schema auth; create schema budget_v2; create schema pras_private;
    create table budget_v2.members(user_id uuid primary key, active boolean, removed_at timestamptz, system_admin boolean, finance_admin boolean, role_code text, display_name text);
    create function auth.uid() returns uuid language sql stable as $$select current_setting('qa.actor',true)::uuid$$;
    create function budget_v2.require_workspace_system_admin() returns void language plpgsql stable as $$begin
      if current_setting('qa.mfa',true)<>'yes' or not exists(select from budget_v2.members where user_id=auth.uid() and active and system_admin) then raise exception 'not admin' using errcode='42501'; end if;
    end;$$;
    insert into budget_v2.members values
      ('${id(1)}',true,null,true,true,'approver','Admin'),
      ('${id(2)}',true,null,false,false,'data_entry','Employee'),
      ('${id(3)}',true,null,false,false,'report_viewer','Other');
  `);
  await db.exec(fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261219011200_workspace_role_assignment.sql'),'utf8'));
  const actor=async (i,mfa=true)=>db.exec("set qa.actor='"+id(i)+"'; set qa.mfa='"+(mfa?'yes':'no')+"'");
  const role=async(i,value)=>db.query('select public.budget_v2_set_workspace_role($1,$2)',[id(i),value]);
  await actor(2);await assert.rejects(role(2,'finance_manager'),{code:'42501'});
  await actor(1,false);await assert.rejects(role(2,'finance_manager'),{code:'42501'});
  await actor(1);await assert.rejects(role(1,'system_admin'),{code:'55006'});
  await role(2,'finance_manager');await role(1,'system_admin');
  await assert.rejects(role(2,'portal_roles_only'),{code:'55006'});
  await assert.rejects(db.query('update budget_v2.members set active=false where user_id=$1',[id(2)]),{code:'55006'});
  assert.deepEqual((await db.query('select system_admin,finance_admin,role_code,display_name from budget_v2.members order by user_id')).rows,[
   {system_admin:true,finance_admin:false,role_code:'approver',display_name:'Admin'},
   {system_admin:false,finance_admin:true,role_code:'data_entry',display_name:'Employee'},
   {system_admin:false,finance_admin:false,role_code:'report_viewer',display_name:'Other'}
  ]);
  console.log('PASS assign Finance to existing account only, distinct administrator role, MFA and last-Finance guard; profiles unchanged');
 }finally{await db.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
