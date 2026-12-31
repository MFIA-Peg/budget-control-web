const assert=require('node:assert/strict');
const X=require('../vendor/exceljs-4.4.0.min.js');
require('../project-budget-cost-centers.js');
require('../project-budget-benchmarks.js');
require('../project-budget-commercial.js');
require('../project-budget-construction.js');
require('../project-multiproject.js');
require('../project-budget-bulk.js');
require('../project-budget-combined.js');
const B=global.ProjectBudgetConstruction,R=global.ProjectBudgetBenchmarks;
assert.equal(R.items.filter(x=>x.group==='direct').length,12);
assert.equal(R.items.filter(x=>x.group==='overhead').length,4);
const wb=B.build(X,'',false);
assert(wb.getWorksheet('Rented Equipment'));assert(wb.getWorksheet('Fuel Utilities General Svcs'));
for(const x of R.items.filter(x=>x.key.startsWith('custom_')&&x.label!=='Transportation & Logistics'||['contract','administrative'].includes(x.key))){
 const w=wb.getWorksheet(x.sheet);assert(w,x.label);w.addRow(['Synthetic '+x.label,'2027-01-02',2,'EA',10,0,'1',0]);
}
wb.getWorksheet('Transportation & Logistics').addRow(['Truck','2027-01-02',2,10,0,'1',0]);
wb.getWorksheet('Materials & Components').addRow(['Material','2027-01-02',2,'EA',10,0,'1',0]);
wb.getWorksheet('Maintenance & Consumables').addRow(['Maintenance','2027-01-02',2,'EA',10,0,'1',0]);
const parsed=B.parse(wb,{costCenters:false});assert.deepEqual(parsed.errors,[]);assert.equal(parsed.costs.length,13);
for(const r of parsed.costs)assert.equal(B.amount(r),2000);
const raw=new X.Workbook();for(let i=0;i<B.names.length;i++)raw.addWorksheet(B.names[i]).addRow(B.headers[i]);
raw.getWorksheet('2- Logistic Cost').addRow(['Truck','2027-01-02',1,40,0,1,0]);raw.getWorksheet('7- Other Cost').addRow(['Other','2027-01-02',1,'EA',30,0,1,0]);
const old=B.parse(raw,{costCenters:false});assert.deepEqual(old.errors,[]);assert.equal(old.costs[0].kind,R.byName.get('Transportation & Logistics').key);assert.equal(old.costs[1].kind,R.byName.get('Other Direct Costs').key);assert.equal(old.costs.reduce((a,b)=>a+B.amount(b),0),7000);
const scope={company:'A',department:'1',year:2027};const workspace={categories:R.items.map(x=>({key:x.key,label:x.label,enabled:x.group!=='legacy'}))};
const combined=global.ProjectBudgetCombined.build(X,scope,1,workspace,[]);assert(combined.worksheets.every(s=>s.name.length<=31));assert(combined.getWorksheet('P01 Fuel Utilities General Svcs'));const a=combined.getWorksheet('Department Budget');assert.equal(a.getCell('D1').value,'Category Key');assert.equal(a.getCell('D2').dataValidation.type,'list');a.getRow(2).values=['L1','goal_cost','2027-01-01','Fuel, Utilities & General Services',50,'Test','','',''];const rows=global.ProjectBudgetBulk.parse(combined,scope.company,scope.department,scope.year,workspace);assert.equal(rows[0].category,R.byName.get('Fuel, Utilities & General Services').key);
console.log('PASS benchmark: shared categories, reference totals, current/legacy Excel format, named dropdown, quantity x rate.');
