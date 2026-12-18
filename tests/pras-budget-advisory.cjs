const assert=require('node:assert/strict');
const {summary}=require('../pras-budget-advisory');
assert.deepEqual(summary(null,'ar'),[]);
assert.deepEqual(summary({state:'within_budget',shortfall_sar:'0'},'en'),[]);
assert.deepEqual(summary({state:'missing_budget',shortfall_sar:null},'en'),
  ['Outside budget: no approved budget line. Approval can continue.']);
assert.deepEqual(summary({state:'over_budget',shortfall_sar:'1.25'},'ar'),
  ['خارج الموازنة بمبلغ 1.25 ريال. يمكن متابعة الموافقة.']);
assert.deepEqual(summary({state:'over_budget',shortfall_sar:'<script>'},'en'),
  ['Outside budget. Approval can continue.']);
assert.equal(summary([{state:'within_budget'},{state:'missing_budget'},{state:'over_budget',shortfall_sar:'44'}],'en').length,2);
console.log('PASS non-blocking budget advisory rendering in English and Arabic');
