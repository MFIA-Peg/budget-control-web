const test=require('node:test');
const assert=require('node:assert/strict');
require('../project-budget-cost-centers.js');
const C=globalThis.ProjectBudgetCostCenters;
test('five cost centers and unchanged legacy classification',()=>{
 assert.equal(C.centers.length,5);
 for(const c of C.centers){assert.equal(C.parse(c.label),c.code);assert.equal(C.parse(c.code),c.code);}
 assert.equal(C.code({}),C.unassigned);
 assert.doesNotThrow(()=>C.validate({}));
 for(const invalid of ['',null,'other'])assert.throws(()=>C.validate({costCenter:invalid}));
 assert.throws(()=>C.parse('',{required:true}));
});
test('one amount per cost line and lane, no duplication across centers',()=>{
 const lines=C.centers.flatMap((c,i)=>[{key:'materials',lane:'plan',cents:(i+1)*100,r:{costCenter:c.code}},{key:'labor',lane:'actual',cents:(i+1)*10,r:{costCenter:c.code}}]);
 lines.push({key:'materials',lane:'plan',cents:50,r:{}});
 const groups=C.summary(lines);
 const amounts=[...groups.values()].flatMap(g=>[...g.values()]).reduce((a,b)=>({plan:a.plan+b.plan,actual:a.actual+b.actual}),{plan:0,actual:0});
 assert.deepEqual(amounts,{plan:1550,actual:150});
 assert.equal(groups.get(C.unassigned).get('materials').plan,50);
 const rows=lines.map(r=>r.r);
 assert.equal(C.rowsFor(rows,C.all).length,11);
 assert.equal(C.rowsFor(rows,'installation').length,2);
 assert.equal(C.rowsFor(rows,C.unassigned).length,1);
});
test('optional cost center mode safely infers historic classification and protects assigned costs',()=>{
 const o={data:{plan:{materials:[{amount:100}]},actual:{}}};
 assert.equal(C.enabled(o),false);C.setMode(o,'subdivided');assert.equal(C.enabled(o),true);
 C.setMode(o,'main');assert.equal(C.enabled(o),false);
 const prior={data:{plan:{materials:[{costCenter:'maintenance'}]},actual:{}}};
 assert.equal(C.enabled(prior),true);assert.throws(()=>C.setMode(prior,'main'),/preserve/);
 const p={constructionPurchases:[{costCenter:'installation'}]};assert.equal(C.enabled(p),true);assert.throws(()=>C.setMode(p,'main'),/preserve/);
});
