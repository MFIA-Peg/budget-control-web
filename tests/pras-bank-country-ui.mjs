import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import vm from 'node:vm';

const source = name => readFileSync(new URL('../'+name,import.meta.url),'utf8');
test('both bank forms allow ISO country selection and preserve saved countries', () => {
  const html = source('payments-management.html');
  assert.equal((html.match(/<select name="country" required>/g) ?? []).length,2);
  assert.match(source('payments-management.js'),/bankAccounts\.fillCountries\(country\)/);
  const window = {};
  class Option { constructor(text,value) { Object.assign(this,{text,value}); } }
  vm.runInNewContext(source('pras-bank-accounts.js'),{
    window,Intl,Option,document:{querySelector(){ return {addEventListener(){}}; }},
  });
  const {fillCountries} = window.createPrasBankAccounts({});
  const control = {replaceChildren(...options){ this.options = options; }};
  fillCountries(control);
  assert.equal(control.value,'SA');
  assert.equal(control.options.length,249);
  assert.ok(control.options.some(option=>option.value==='SA' && option.text==='Saudi Arabia (SA)'));
  assert.ok(control.options.some(option=>option.value==='AE'));
  control.value = 'US';
  assert.equal(control.value,'US');
  fillCountries(control,'GB');
  assert.equal(control.value,'GB');
  fillCountries(control,'XK');
  assert.equal(control.value,'XK');
});
