const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const {PGlite} = require('@electric-sql/pglite');
const here = name=>path.join(__dirname,'..',name);
const sqlSource = fs.readFileSync(here('supabase/migrations/20261218235900_pras_department_project_views.sql'),'utf8');
const uuid = n=>'00000000-0000-0000-0000-'+String(n).padStart(12,'0');
const [company,draft,oldDraft,center,actor] = [1,2,3,4,5].map(uuid);
async function pg() {
  const db=await PGlite.create();
  try {
    await db.exec(`
      set check_function_bodies=off;
      create schema pras_private; create schema budget_v2;
      create table pras_private.departments(id bigint primary key,name text);
      create table pras_private.cost_centers(id uuid primary key,company_id uuid,department_id bigint,code text,department_name text);
      create table pras_private.payment_drafts(id uuid primary key,due_date date,amount numeric,purpose text,currency text,
        cost_center_id uuid,beneficiary_id uuid,project_name text);
      create table pras_private.payment_request_submissions(draft_id uuid primary key,company_id uuid,reference text,status text,
        submitted_at timestamptz,fx_total_sar numeric,treasury_account_id uuid);
      create table pras_private.payment_executions(draft_id uuid,amount_sar numeric,executed_on date,payment_reference text);
      create table pras_private.treasury_accounts(id uuid,label text);
      create table pras_private.beneficiaries(id uuid,company_id uuid,name text);
      create table pras_private.payment_documents(id uuid,draft_id uuid,filename text,uploaded_at timestamptz,withdrawn_at timestamptz);
      create table pras_private.payment_first_submissions(draft_id uuid primary key,snapshot jsonb,document_ids uuid[]);
      create table pras_private.payment_request_events(id bigint generated always as identity,draft_id uuid,event text,actor_id uuid,recorded_at timestamptz);
      create table budget_v2.members(user_id uuid,display_name text);
      create function pras_private.require_payment_report_access(uuid) returns void language sql as \$\$select null::void\$\$;
      create function pras_private.require_payment_provenance_access(uuid) returns void language sql as \$\$select null::void\$\$;
      create function pras_private.functional_draft_allowed(uuid) returns boolean language sql as \$\$select true\$\$;
      create function pras_private.can_read_outstanding_bank_payments(uuid) returns boolean language sql as \$\$select true\$\$;
      insert into pras_private.departments values (1,'Fabrication Department');
      insert into pras_private.cost_centers values ('${center}','${company}',1,'HIDDEN-CENTER','WRONG-DEPARTMENT');
      insert into pras_private.payment_drafts values
        ('${draft}',current_date,2,'Purchase','SAR','${center}',null,'Bridge Project'),
        ('${oldDraft}',current_date,10,'Admin','SAR','${center}',null,null);
      insert into pras_private.payment_request_submissions values
        ('${draft}','${company}','R1','pending_finance',now(),null,null),
        ('${oldDraft}','${company}','R2','pending_finance',now(),null,null);
      insert into budget_v2.members values ('${actor}','Creator');
      insert into pras_private.payment_first_submissions values ('${oldDraft}','{"cost_center_id":"HISTORICAL-CENTER","reference":"ORIGINAL-R2"}','{}');
    `);
    await db.exec(sqlSource);
    await db.exec(`
      create trigger fixture_original after insert on pras_private.payment_request_events
        for each row execute function pras_private.capture_payment_first_submission();
      insert into pras_private.payment_request_events(draft_id,event,actor_id,recorded_at)
        values ('${draft}','submitted','${actor}',now());
    `);
    const report=async(dimension,term)=>(await db.query(
      'select public.budget_v2_pras_payment_report_by($1::uuid,\'outstanding\',null,null,0,$2,$3) result',[company,dimension,term]
    )).rows[0].result;
    const rows=await report('all',null);
    assert.equal(rows.length,2);
    assert.equal(rows[0].department,'Fabrication Department');
    assert.equal((await report('project','bridge'))[0].project,'Bridge Project');
    assert.equal((await report('department','wrong-department')).length,0);
    assert.equal((await report('department','fabrication')).length,2);
    assert.ok(!JSON.stringify(rows).includes('HIDDEN-CENTER'));
    await assert.rejects(report('center','HIDDEN-CENTER'),{code:'22023'});
    const original=async id=>(await db.query('select public.budget_v2_pras_payment_provenance($1::uuid) result',[id])).rows[0].result.original;
    assert.equal((await original(draft)).department,'Fabrication Department');
    assert.equal((await original(draft)).project,'Bridge Project');
    assert.deepEqual(await original(oldDraft),{reference:'ORIGINAL-R2',attachments:[]});
    assert.equal((await db.query('select snapshot from pras_private.payment_first_submissions where draft_id=$1',[oldDraft])).rows[0].snapshot.cost_center_id,'HISTORICAL-CENTER');
    console.log('PASS isolated PostgreSQL department/project reporting and original snapshot projection (no historical mutation)');
  } finally {await db.close();}
}
async function browserTest() {
  const {chromium}=require('playwright');
  const pkg=process.env.CHROMIUM_EXECUTABLE ? null : (await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true,executablePath:process.env.CHROMIUM_EXECUTABLE || await pkg.executablePath(),args:pkg?.args||[]});
  try {
    const page=await browser.newPage();
    await page.route('**/*',r=>r.abort());
    await page.setContent(fs.readFileSync(here('payments-management.html'),'utf8')
      .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi,'').replace(/<link\b[^>]*>/gi,''));
    for(const name of ['pras-payment-reports.js','pras-payment-provenance.js']) await page.addScriptTag({path:here(name)});
    await page.evaluate(()=>{
      const $=s=>document.querySelector(s);
      const record={id:'r1',reference:'TEST',department:'Actual Department',project:'Current Project',cost_center:'DO-NOT-SHOW',amount_sar:123,status:'pending_finance'};
      const feedback=(s,text)=>{$(s).textContent=text;};
      window.testRequests=[];
      const rpc=async(name,args)=>{
        window.testRequests.push([name,args]);
        if(name==='payment_report_by')return [record];
        if(name==='payment_provenance')return {original:{reference:'TEST',department:'Original Department',project:'Original Project',cost_center_id:'DO-NOT-SHOW'},events:[]};
        throw Error(name);
      };
      const report=window.createPrasPaymentReports({rpc,feedback,execution:{}});
      const provenance=window.createPrasPaymentProvenance({rpc,feedback});
      for(let node=$('#payment-reports');node;node=node.parentElement)node.hidden=false;
      $('#payment-reports').open=true;
      report.selectCompany({id:'org',role:'finance'});
      document.body.append(...provenance.controls(record,'#payment-report-feedback'));
      window.pdfText=[];
      const orig=CanvasRenderingContext2D.prototype.fillText;
      CanvasRenderingContext2D.prototype.fillText=function(text,...args){
        window.pdfText.push(text);return orig.call(this,text,...args);
      };
    });
    await page.locator('#payment-report-rows').getByText('Actual Department').waitFor();
    assert.equal(await page.locator('#payment-report-table').getByRole('columnheader',{name:'Cost Center'}).count(),0);
    assert.equal(await page.locator('#payment-report-rows').getByText('Current Project').count(),1);
    assert.equal(await page.locator('#payment-report-rows').getByText('DO-NOT-SHOW').count(),0);
    await page.locator('[name=dimension]').selectOption('project');
    await page.locator('#payment-report-filter').evaluate(form=>form.requestSubmit());
    await page.waitForFunction(()=>window.testRequests.some(([name,args])=>name==='payment_report_by'&&args.p_dimension==='project'));
    await page.getByRole('button',{name:'Original Request',exact:true}).click();
    const dialog=page.getByRole('dialog',{name:'Original Request'});
    await dialog.getByText('Original Department').waitFor();
    assert.equal(await dialog.getByText('Original Project').count(),1);
    assert.equal(await dialog.getByText('DO-NOT-SHOW').count(),0);
    await dialog.getByRole('button',{name:'Close',exact:true}).click();
    await page.getByRole('button',{name:'Open Payment Report PDF'}).click();
    await page.waitForFunction(()=>window.pdfText.includes('Department: Actual Department'));
    assert.ok((await page.evaluate(()=>window.pdfText)).includes('Project: Current Project'));
    assert.ok(!(await page.evaluate(()=>window.pdfText)).some(line=>line.includes('DO-NOT-SHOW')));
    console.log('PASS Chromium report filters, document dialog, and generated PDF content with actual department/project fields');
  } finally {await browser.close();}
}
(async()=>{await pg();if(process.env.TEST_BROWSER==='1')await browserTest();})()
  .catch(error=>{console.error(error);process.exitCode=1;});
