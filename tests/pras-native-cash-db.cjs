const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const root=name=>path.join(__dirname,'..',name);
const id=n=>'00000000-0000-0000-0000-'+String(n).padStart(12,'0');
const [company,other,creator,manager,treasury,accounting,finance, outsider, request,badRequest,projectManager]=Array.from({length:11},(_,i)=>id(i+1));
(async()=>{
  const db=await PGlite.create();
  try {
    await db.exec(`
      set check_function_bodies=off;
      create role anon; create role authenticated;
      create schema auth; create schema budget_v2; create schema pras_private;
      create function auth.uid() returns uuid language sql stable as \$\$select nullif(current_setting('test.actor',true),'')::uuid\$\$;
      create table budget_v2.members(user_id uuid primary key,display_name text,active boolean default true,removed_at timestamptz);
      create table budget_v2.pras_portal_access(user_id uuid primary key);
      create table pras_private.companies(id uuid primary key);
      create table pras_private.departments(id bigint primary key,name text);
      create table pras_private.projects(id bigint primary key,department_id bigint,name text,status text);
      create table pras_private.project_manager_assignments(company_id uuid,project_id bigint,user_id uuid);
      create table pras_private.central_effective(member uuid,company_id uuid,department_id text,portal text,path text);
      create function public.budget_v2_pras_access() returns boolean language sql stable as \$\$select true\$\$;
      create function pras_private.review_mfa_ok() returns boolean language sql stable as \$\$select true\$\$;
      create function pras_private.recent_review_totp() returns boolean language sql stable as \$\$select true\$\$;
      create function pras_private.admin_state() returns text language sql stable as \$\$select 'landing'::text\$\$;
      create function pras_private.require_open_fiscal_date(uuid,date) returns void language plpgsql as \$\$
      begin if $2>=date '2027-03-01' then raise exception 'Fiscal period closed' using errcode='22023';end if;end;\$\$;
      create function pras_private.require_approval_amount(uuid,uuid,numeric) returns void language plpgsql as \$\$
      begin if $3>1000 then raise exception 'Approval limit exceeded' using errcode='22023'; end if; end;\$\$;
      create function pras_private.payment_execution_proof(text,text) returns bytea language plpgsql as \$\$
        begin if $2<>'application/pdf' or $1<>encode(convert_to('%PDF-1.4','UTF8'),'base64') then
          raise exception 'Invalid PDF'; end if;return decode($1,'base64');end;\$\$;
      insert into pras_private.companies values ('${company}'),('${other}');
      insert into pras_private.departments values (1,'Source Dept'),(2,'Fabrication'),(3,'Other Dept');
      insert into pras_private.projects values (11,2,'Bridge','active');
      insert into budget_v2.members(user_id,display_name) values ('${creator}','Creator'),('${manager}','Manager'),
        ('${treasury}','Treasury'),('${accounting}','Accounting'),('${finance}','Finance'),('${outsider}','Other'),('${projectManager}','Project Manager');
      insert into budget_v2.pras_portal_access select user_id from budget_v2.members;
      insert into pras_private.central_effective
        select voter::uuid,cid::uuid,dept,'pras',cid||'/'||dept||'/pras/'||leaf from (values
          ('${creator}','${company}','1','creator/add'),('${creator}','${company}','1','creator/edit'),('${creator}','${company}','1','creator/delete'),
          ('${manager}','${company}','2','manager/review'),('${treasury}','${company}','2','cash/add'),
          ('${accounting}','${company}','2','accounting/post'),('${accounting}','${company}','2','finance/approve'),
          ('${finance}','${company}','2','finance/approve'),('${outsider}','${other}','2','accounting/post'),
          ('${projectManager}','${company}','2','project/review')) as roles(voter,cid,dept,leaf);
      insert into pras_private.project_manager_assignments values ('${company}',11,'${projectManager}');
    `);
    for(const name of ['20261218235000_pras_native_department_budgets.sql','20261219007000_pras_native_cash_requests.sql'])
      await db.exec(fs.readFileSync(root('supabase/migrations/'+name),'utf8'));
    await db.exec(`
      insert into pras_private.payment_company_departments values ('${company}',1,true),('${company}',2,true),('${other}',2,true);
      insert into pras_private.payment_company_projects values ('${company}',2,11);
      insert into pras_private.payment_filing_delegations(member,company_id,origin_department_id,charged_department_id,project_id)
      values ('${creator}','${company}',1,2,null),('${creator}','${company}',1,2,11);
    `);
    const one=async(sql,args=[])=>(await db.query(sql,args)).rows[0].result;
    const who=actor=>db.query("select set_config('test.actor',$1,false)",[actor]);
    const queue=scope=>one('select public.budget_v2_pras_native_cash_workspace(0,$1) result',[scope]);
    const detail=pid=>one('select public.budget_v2_pras_native_cash_detail($1) result',[pid]);
    const proof=pid=>one('select public.budget_v2_pras_native_cash_document($1,1,1) result',[pid]);
    const docs=[{name:'proof.pdf',mime:'application/pdf',base64:Buffer.from('%PDF-1.4').toString('base64')}];
    const lines=[{movement_on:'2027-01-15',beneficiary:'Demo Vendor',purpose:'Parts',amount_sar:'40.01',documents:docs},
      {movement_on:'2027-02-15',beneficiary:'Demo Vendor',purpose:'Other parts',amount_sar:'59.99',documents:docs}];
    const save=({rid=request,version=null,project=null,send=false,rows=lines,title='Cash parts'}={})=>one(
      'select public.budget_v2_pras_save_native_cash($1,$2,$3,1,2,$4,$5,$6::jsonb,$7) result',
      [rid,version,company,project,title,JSON.stringify(rows),send]);
    const decide=(version,approve=true,note=null,rid=request)=>one(
      'select public.budget_v2_pras_decide_native_cash($1,$2,$3,$4) result',[rid,version,approve,note]);
    await who(outsider);
    await assert.rejects(save(),{code:'42501'});
    await who(creator);
    await assert.rejects(save({rid:badRequest,rows:[{...lines[0],documents:[{...docs[0],base64:'wrong'}]}]}),/Invalid PDF/);
    assert.equal((await queue('creator_drafts')).length,0);
    assert.equal(await save(),1);
    assert.equal((await queue('creator_drafts'))[0].department,'Fabrication');
    assert.equal((await detail(request)).origin_department_id,'1');
    await assert.rejects(save({version:1,send:true,rows:[{...lines[0],movement_on:'2027-03-12'}]}),/Fiscal period closed/);
    assert.equal(await save({version:1,send:true}),2);
    await assert.rejects(decide(2),{code:'42501'});
    await who(outsider);
    assert.deepEqual(await queue('department'),[]);
    await assert.rejects(detail(request),{code:'42501'});
    await assert.rejects(proof(request),{code:'42501'});
    await who(manager);
    assert.equal((await queue('department'))[0].budget_advisory[0].state,'missing_budget');
    assert.equal(await decide(2),'treasury');
    await who(treasury);
    assert.equal(await decide(3),'accounting_audit');
    await assert.rejects(decide(4),{code:'42501'});
    await who(accounting);
    assert.equal((await proof(request)).filename,'proof.pdf');
    assert.equal(await decide(4),'finance');
    await assert.rejects(decide(5),{code:'42501'}); // audit actor cannot do final finance approval
    await who(finance);
    assert.equal((await queue('initial'))[0].budget_advisory.length,2);
    assert.equal(await decide(5),'accounting_posting');
    const ledger=async()=> (await db.query('select amount_sar::text,state from pras_private.department_payment_budget_allocations order by amount_sar')).rows;
    assert.deepEqual(await ledger(),[{amount_sar:'40.01',state:'reserved'},{amount_sar:'59.99',state:'reserved'}]);
    await who(accounting);
    await assert.rejects(decide(6),/posting reference/);
    assert.equal(await decide(6,false,'Improve attachment'),'returned');
    assert.ok((await ledger()).every(r=>r.state==='released'));
    await who(creator);
    await assert.rejects(save({version:7,send:true,title:'Changed after payout'}),/Only supporting documents/);
    assert.equal(await save({version:7,send:true,rows:[{...lines[0],documents:[{...docs[0],name:'corrected.pdf'}]},lines[1]]}),8);
    assert.equal((await detail(request)).status,'accounting_audit');
    assert.equal((await proof(request)).filename,'corrected.pdf');
    assert.ok((await db.query("select from pras_private.native_cash_proofs where filename='proof.pdf'")).rows.length>0);
    await assert.rejects(decide(8),{code:'42501'});
    await who(accounting); await decide(8);
    await who(finance); await decide(9);
    await who(accounting); assert.equal(await decide(10,true,'GL-POST-1'),'posted');
    assert.ok((await ledger()).every(r=>r.state==='posted'));
    assert.equal((await detail(request)).events.filter(v=>v.status==='treasury').length,1);
    await db.query('insert into pras_private.central_effective values($1,$2,\'2\',\'pras\',$3)',[outsider,company,`${company}/2/pras/report/read`]);
    await who(outsider);
    assert.equal((await queue('history'))[0].can_open_documents,false);
    await assert.rejects(proof(request),{code:'42501'});
    await who(creator);
    assert.equal(await save({rid:badRequest,project:11,send:true}),1);
    await who(manager);
    assert.deepEqual(await queue('project'),[]);
    await who(projectManager);
    assert.equal((await queue('project'))[0].project,'Bridge');
    assert.equal(await decide(1,true,null,badRequest),'treasury');
    console.log('PASS native cash draft, project/department approval, fiscal and role denial, immutable proof correction, reconciled budget and posting');
  } finally {await db.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
