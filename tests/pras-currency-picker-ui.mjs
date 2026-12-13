import {readFileSync} from 'node:fs';
import assert from 'node:assert/strict';
import vm from 'node:vm';

const source = name => readFileSync(new URL('../'+name,import.meta.url),'utf8');
const h = source('payments-management.html');
assert.equal((h.match(/data-pras-currency>/g) ?? []).length,4);
assert.doesNotMatch(h,/Pay a third party|pras-third-party-drafts/);
for (const name of ['payments-management.js','pras-payment-requests.js','pras-payment-execution.js',
  'pras-fx-rates.js','pras-bank-accounts.js','pras-currency-picker.js']) {
  const script = source(name);
  new vm.Script(script);
  assert.doesNotMatch(script,/submit_third_party_payment|save_payment_with_third_party/);
}
class Option { constructor(text,value){ Object.assign(this,{text,value}); } }
const window={};
vm.runInNewContext(source('pras-currency-picker.js'),
  {window, Option, Event, Intl, document:{documentElement:{lang:'en'}}});
const search={value:'',setAttribute(){}};
const status={};
const picker={querySelector:s=>s.startsWith('input')?search:status};
const events=[];
const select={closest:()=>picker,replaceChildren(...options){this.options=options;},focus(){this.focused=true;},
  dispatchEvent(event){events.push(event.type);}};
window.prasCurrencyPicker(select,'SAR');
assert.equal(select.value,'SAR');
assert.ok(select.options.length>100);
search.value='dollar canadian'; search.oninput();
assert.deepEqual(select.options.map(o=>o.value),['','SAR','CAD']);
search.onkeydown({key:'Enter',preventDefault(){}});
assert.equal(select.value,'CAD');
assert.deepEqual(events,['input','change']);
assert.equal(select.focused,true);
search.value='ريال سعودي'; search.oninput();
assert.ok(select.options.some(option=>option.value==='SAR'));
search.value='not a currency'; search.oninput();
assert.equal(status.hidden,false);
assert.equal(select.value,'CAD');
window.prasCurrencyPicker(select,'DEM');
assert.equal(search.value,'');
assert.equal(select.value,'DEM');
window.prasCurrencyPicker(select,'',{foreignOnly:true});
assert.ok(!select.options.some(option=>option.value==='SAR'));
console.log('PASS searchable currency lists, saved choices, keyboard selection, direct-payment UI and JavaScript syntax');
