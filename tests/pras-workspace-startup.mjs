import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const html = readFileSync('payments-management.html','utf8');
const source = readFileSync('payments-management.js','utf8');
const ids = new Set([...html.matchAll(/\bid="([^"]+)"/g)].map(match=>match[1]));
const first = source.indexOf('  function clearWorkspace()');
const last = source.indexOf('  async function initialize()',first);
assert.ok(first>=0&&last>first);
const reset = source.slice(first,last);

const element = () => ({dataset:{},reset(){},replaceChildren(){},querySelectorAll(){return[];},
  elements:{company:{replaceChildren(){}}}});
const handlers = {configure(){},reset(){},clearCreator(){}};
const box = {
  $: selector => ids.has(selector.slice(1)) ? element() : null,
  clearTimeout(){},feedback(){},clearPayeeDetails(){},clearRegistryResults(){},
  registryRequest:0,pickerRequest:0,paymentRequest:0,overviewRun:0,pickerTimer:0,
  registryDialog:element(),registry:element(),registrySearch:element(),
  beneficiaryForm:element(),beneficiaryDialog:element(),draftDialog:element(),draftForm:element(),
  operations:element(),nativeFiling:{close(){}},nativeOrganization:{reset(){}},filingAdmin:{reset(){}},
  projectBudgetAlerts:{reset(){}},payrollProcessing:{reset(){}},payrollReview:{reset(){}},payrollReviewRegion:element()
};
for(const name of ['sessionGuard','masterData','functionalAccess','documents','sessionAudit','paymentBackup',
  'masterReviewBackup','treasuryLimits','fiscal','fxPolicy','approverLimit','requesterAccess','workflow',
  'projectLinks','notifications','beneficiaryReview','handoff']) box[name]=handlers;
vm.runInNewContext(reset+'clearWorkspace();',box);
assert.equal(box.operations.hidden,true);
assert.equal(box.payrollReviewRegion.hidden,true);
assert.match(html,/payments-management\.js\?v=native-operating-access-1/);
console.log('PASS workspace reset with the current template and without the removed Users frame');
