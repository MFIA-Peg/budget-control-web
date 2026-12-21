const assert=require('node:assert/strict');
const {readFileSync}=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
(async()=>{
 const db=new PGlite();
 try{
 await db.exec(`create role anon; create role authenticated; create schema project_budget_live;
 create table project_budget_live.budgets(id uuid primary key,reference_project_id bigint);
 create table project_budget_live.detail_keys(budget_id uuid,key text unique,primary key(budget_id,key));
 create function project_budget_live.norm(t text) returns text language sql immutable as $$select lower(btrim(coalesce(t,'')))$$;
 create function project_budget_live.amount(k text,r jsonb) returns numeric language sql immutable as $$select (r->>'amount')::numeric$$;
 insert into project_budget_live.budgets values('00000000-0000-0000-0000-000000000001',null),('00000000-0000-0000-0000-000000000002',null);`);
 await db.exec(readFileSync(path.join(__dirname,'../supabase/migrations/20261221120500_budget_actual_movement_reference.sql'),'utf8'));
 const a='00000000-0000-0000-0000-000000000001',b='00000000-0000-0000-0000-000000000002';
 const row={mode:'Detailed',source:'ERP-100',movementType:'Issue',date:'2027-01-05',item:'Pipe',amount:100};
 const second={...row,movementReviewed:true,duplicateReviewId:'aabbccdd-1234-4234-9234-aabbccddeeff'};
 const legacy={...row};delete legacy.movementType;
 const save=(id,rows)=>db.query('select project_budget_live.replace_keys($1,$2::jsonb)',[id,JSON.stringify({data:{plan:{},actual:{materials:rows}}})]);
 const count=async id=>Number((await db.query('select count(*) as n from project_budget_live.detail_keys where budget_id=$1',[id])).rows[0].n);
 await save(a,[row]);assert.equal(await count(a),1);
 await assert.rejects(save(a,[row,row]),/Duplicate or conflicting/);
 await save(a,[row,second]);assert.equal(await count(a),2);
 await assert.rejects(save(b,[row]),/Duplicate or conflicting/);
 await assert.rejects(save(b,[legacy]),/Duplicate or conflicting/);
 await assert.rejects(save(a,[row,{...row,amount:120}]),/Duplicate or conflicting/);
 await assert.rejects(save(a,[row,legacy]),/Duplicate or conflicting/);
 await assert.rejects(save(a,[row,{...second,duplicateReviewId:'bad'}]),/explicitly accepted/);
 await assert.rejects(save(a,[second,{...second,item:'Other'}]),/cannot be reused|Duplicate or conflicting/);
 await save(a,[row,{...row,movementType:'Invoice'},{...row,item:'Other'}]);assert.equal(await count(a),3);
 await save(a,[{...row,amount:120}]);assert.equal(await count(a),1);
 await save(a,[legacy]);await assert.rejects(save(b,[row]),/Duplicate or conflicting/);
 await save(a,[]);await save(b,[row]);assert.equal(await count(b),1);
 console.log('PASS: actual movement references, explicit repeated cost acceptance, legacy and cross-budget duplicate protection');
 }finally{await db.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
