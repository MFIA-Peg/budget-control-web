const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
(async()=>{
 const db=new PGlite();
 try{
  await db.exec("create schema project_budget_live; create function project_budget_live.num(t text) returns numeric language sql immutable as $$select coalesce(nullif(t,'')::numeric,0)$$; create function project_budget_live.dt(t text) returns date language sql immutable as $$select nullif(t,'')::date$$;");
  await db.exec(fs.readFileSync(path.resolve(__dirname,'../supabase/migrations/20261220211200_budget_labor_pay_basis.sql'),'utf8'));
  const amount=async(k,row)=>Number((await db.query('select project_budget_live.amount($1,$2::jsonb) as value',[k,JSON.stringify(row)])).rows[0].value);
  const base={mode:'Detailed',job:'Fixture',start:'2027-01-01',end:'2027-06-30',benefits:'85'};
  assert.equal(await amount('labor',{...base,laborBasis:'Monthly',laborRate:'4500',divisor:'26'}),50227.50);
  assert.equal(await amount('labor',{...base,laborBasis:'Daily',laborRate:'100'}),33485);
  assert.equal(await amount('labor',{...base,laborBasis:'Daily',laborRate:'100',days:'10'}),1850);
  assert.equal(await amount('labor',{...base,laborBasis:'Hourly',laborRate:'30',laborHours:'100'}),5550);
  assert.equal(await amount('labor',{...base,monthly:'4500',divisor:'26',pattern:'All days'}),57954.81);
  assert.equal(await amount('assets',{mode:'Detailed',item:'Asset',cost:'50000',life:'60',residual:'0',start:'2027-01-01',end:'2027-08-31'}),6666.67);
  assert.equal(await amount('assets',{mode:'Detailed',item:'Asset',cost:'150000',life:'120',residual:'25000',start:'2027-01-01',end:'2027-08-31'}),8333.33);
  await assert.rejects(amount('labor',{...base,laborBasis:'Hourly',laborRate:'30'}),/positive total labor hours/);
  await assert.rejects(amount('labor',{...base,laborBasis:'Daily',laborRate:'100',days:'182'}),/Workday override exceeds/);
  await assert.rejects(amount('labor',{...base,laborBasis:'invalid',laborRate:'30'}),/Choose Monthly/);
  await db.exec(fs.readFileSync(path.resolve(__dirname,'../supabase/migrations/20261220214400_budget_labor_worker_count.sql'),'utf8'));
  assert.equal(await amount('labor',{...base,laborBasis:'Monthly',laborRate:'4500',workers:'3'}),150682.50);
  assert.equal(await amount('labor',{...base,laborBasis:'Daily',laborRate:'100',workers:2}),66970);
  assert.equal(await amount('labor',{...base,laborBasis:'Hourly',laborRate:'30',laborHours:'100',workers:4}),22200);
  assert.equal(await amount('labor',{...base,laborBasis:'Monthly',laborRate:'4500'}),50227.50);
  assert.equal(await amount('labor',{...base,monthly:'4500',divisor:'26',pattern:'All days'}),57954.81);
  assert.equal(await amount('labor',{...base,laborBasis:'Monthly',laborRate:'4500',workers:'1.0'}),50227.50);
  for(const workers of [0,-1,1.5,'','bad',1000000000001])await assert.rejects(amount('labor',{...base,laborBasis:'Monthly',laborRate:'4500',workers}),/positive whole number/);
  console.log('PASS: database labor pay bases, legacy behavior and asset depreciation match intended amounts');
 }finally{await db.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
