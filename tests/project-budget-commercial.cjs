const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const C=require('../project-budget-commercial.js');
(async()=>{
 const o={...C.defaults({advancePct:20,retentionPct:10}),ref:'EST-T',projectValueBeforeVat:100000,projectVatRate:15,projectVatAmount:15000,projectValueAfterVat:115000,advanceInvoiceDate:'2027-01-01',advancePaymentDays:5,advanceRecoveryPct:20,paymentDays:30,retentionBasis:'Customer delivery',retentionDays:90,projectDelivery:'2027-06-30'};
 const regular=[{kind:'Invoice',invoice:'I1',date:'2027-02-01',invoiceInputMode:'Percentage',billingPercent:50},{kind:'Invoice',invoice:'I2',date:'2027-03-01',gross:50000}];
 const result=C.prepare(o,regular);
 assert.deepEqual(result.rows.map(r=>r.gross),[50000,50000,20000]);
 assert.deepEqual(result.rows.map(r=>r.vatAmount),[7500,7500,3000]);
 assert.deepEqual(result.rows.map(r=>r.advanceVatApplied),[1500,1500,0]);
 assert.deepEqual(result.rows.map(r=>r.netCollectibleWithVat),[41000,41000,23000]);
 assert.deepEqual(result.rows.map(r=>r.due),['2027-03-03','2027-03-31','2027-01-06']);
 assert.equal(result.rows[0].retentionDue,'2027-09-28');
 assert.equal(result.unrecovered,0);
 const partial=C.prepare(o,regular.slice(0,1));assert.equal(partial.rows[1].gross,20000);assert.equal(partial.unrecovered,1000000);
 const none=C.prepare({...o,advanceEnabled:'No',advancePct:0,advanceRecoveryPct:0},regular);assert.equal(none.rows.length,2);assert.equal(none.rows[0].netCollectibleWithVat,52500);
 assert.throws(()=>C.prepare({...o,advanceInvoiceDate:'2027-04-01'},regular),/advance must be expected/);
 assert.throws(()=>C.prepare({...o,projectDelivery:''},regular),/retention release/);
 const db=new PGlite();
 try {
  await db.exec(`create role anon;create role authenticated;create schema project_budget_live;
  create table project_budget_live.budgets(id int primary key,document jsonb,stage text);
  create function project_budget_live.num(text) returns numeric language sql immutable as $$select coalesce(nullif($1,'')::numeric,0)$$;
  create function project_budget_live.norm(text) returns text language sql immutable as $$select lower(btrim(coalesce($1,'')))$$;
  create function project_budget_live.dt(text) returns date language sql immutable as $$select nullif($1,'')::date$$;`);
  await db.exec(fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261220190000_project_budget_commercial_terms.sql'),'utf8'));
  const doc={...o,data:{plan:{billing:result.rows},actual:{}}};
  await db.query("insert into project_budget_live.budgets values (1,$1,'draft')",[JSON.stringify(doc)]);
  await db.query("update project_budget_live.budgets set stage='submitted' where id=1");
  await assert.rejects(db.query("update project_budget_live.budgets set document=jsonb_set(document,'{projectVatAmount}','14999') where id=1"),/does not match/);
  await assert.rejects(db.query("update project_budget_live.budgets set document=jsonb_set(document,'{data,plan,billing,0,advance}','500') where id=1"),/does not match/);
  await assert.rejects(db.query("update project_budget_live.budgets set document=jsonb_set(document,'{data,plan,billing,0,due}','\"2027-03-04\"') where id=1"),/due dates/);
  await assert.rejects(db.query("update project_budget_live.budgets set document=document-'commercialTermsVersion' where id=1"),/cannot be removed/);
  await db.query("insert into project_budget_live.budgets values (2,$1,'draft')",[JSON.stringify({projectValueBeforeVat:70,projectValueAfterVat:71,data:{plan:{},actual:{}}})]);
  const under={...o,advanceRecoveryPct:5};under.data={plan:{billing:C.prepare(under,regular).rows},actual:{}};
  await db.query("insert into project_budget_live.budgets values (3,$1,'draft')",[JSON.stringify(under)]);
  await assert.rejects(db.query("update project_budget_live.budgets set stage='submitted' where id=3"),/unrecovered advance/);
  // Real receipt application is limited to the recorded recovery percentage; no cash is invented.
  const invoices=[{kind:'Issued advance invoice',invoice:'A',date:'2027-01-01',gross:20000,vatRate:15},{kind:'Issued invoice',invoice:'R',date:'2027-02-01',gross:50000,hold:10,recoveryPct:20,vatRate:15},{kind:'Actual receipt',invoice:'A-RC',link:'A',date:'2027-01-06',gross:20000},{kind:'Actual receipt',invoice:'R-RC',link:'R',date:'2027-03-04',gross:35000}];
  await db.query("select project_budget_live.validate_billing('actual',$1)",[JSON.stringify(invoices)]);
  await assert.rejects(db.query("select project_budget_live.validate_billing('actual',$1)",[JSON.stringify([...invoices,{kind:'Actual receipt',invoice:'EXCESS',link:'R',date:'2027-03-05',gross:1}])]),/remaining invoice balance/);
  console.log('PASS: contract VAT, dated collections and retention, capped advance recovery, independent server validation, and legacy protection');
 }finally{await db.close()}
})().catch(e=>{console.error(e);process.exit(1)});
