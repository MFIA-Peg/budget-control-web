import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import vm from 'node:vm';

class Element {
  constructor(tag) {
    this.tagName = tag.toUpperCase();
    this.children = [];
    this.attributes = new Map();
    this.events = new Map();
    this.classList = {toggle() {}};
    this.dataset = {};
    this.textContent = '';
    this.value = '';
    this.hidden = false;
  }
  get options() { return this.children; }
  append(child) { this.children.push(child); }
  replaceChildren() { this.children = []; }
  set selectedIndex(index) { this.value = this.children[index]?.value ?? ''; }
  setAttribute(key,value) { this.attributes.set(key,value); }
  hasAttribute(key) { return this.attributes.has(key); }
  toggleAttribute(key,active) { if (active) this.attributes.set(key,''); else this.attributes.delete(key); }
  addEventListener(type,handler) { this.events.set(type,handler); }
  dispatchEvent(event) { this.events.get(event.type)?.(event); }
  contains() { return false; }
  querySelector() { return null; }
  focus() {}
  reset() {}
  showModal() { this.open = true; }
  close() { this.open = false; this.dispatchEvent({type:'close'}); }
}

class CustomEvent {
  constructor(type,{detail} = {}) { this.type = type; this.detail = detail; }
}

const flush = () => new Promise(resolve=>setImmediate(resolve));
const source = path => readFileSync(new URL('../'+path,import.meta.url),'utf8');
const find = (node,predicate) => predicate(node) ? node : node.children.map(child=>find(child,predicate)).find(Boolean);
function fixture() {
  const elements = new Map();
  const get = id => {
    if (!elements.has(id)) {
      const node = new Element('div');
      node.id = id;
      elements.set(id,node);
    }
    return elements.get(id);
  };
  const document = {getElementById:get,createElement:tag=>new Element(tag)};
  class Option extends Element {
    constructor(label,value) {
      super('option');
      this.textContent = label;
      this.value = String(value);
    }
  }
  return {document,get,Option};
}

test('assignments use existing departments and preserve the scope of legacy groups', async () => {
  const {document,get,Option} = fixture();
  const form = get('pras-functional-form');
  const dialog = get('pras-functional-dialog');
  const fields = get('pras-functional-fields');
  const rows = get('pras-functional-rows');
  form.elements = {code:{value:''}};
  const calls = [];
  const directory = {
    companies:[{id:'company-a',name:'Company A'}],
    departments:[{id:'1',name:'Operations'},{id:'2',name:'Finance'},{id:'3',name:'Outside'}],
    projects:[{id:'10',name:'Inside project',departments:['1']},{id:'30',name:'Outside project',departments:['3']}],
    roles:[{id:'creator',name:'Creator',permissions:{create:['new']}}],
    users:[{id:'user',name:'Sample user'}],
    units:[{id:'old',company_id:'company-a',name:'Legacy group',departments:['1','2']}],
    assignments:[{id:'assignment',user_id:'user',user_name:'Sample user',role_id:'creator',company_id:'company-a',unit_id:'old'}],
  };
  class FormData {
    get(name) { return name==='code' ? '123456' : find(fields,node=>node.name===name)?.value ?? null; }
  }
  const window = {};
  vm.runInNewContext(source('pras-functional-access.js'),{window,document,Option,FormData});
  window.createPrasFunctionalAccess({
    rpc:async(action,args)=>{
      if (action==='functional_directory') return directory;
      calls.push([action,args]);
    },
    feedback(){},
    confirmReviewIdentity:async()=>{},
  }).configure(true);
  const panel = get('pras-functional-configuration');
  panel.dispatchEvent(new CustomEvent('pras-functional-section',{detail:'units'}));
  await flush();
  assert.equal(get('pras-functional-title').textContent,'');
  panel.dispatchEvent(new CustomEvent('pras-functional-section',{detail:'assignments'}));
  await flush();
  assert.deepEqual(get('pras-functional-columns').children.map(x=>x.textContent),
    ['User','Role','Company','Department','Project','Actions']);
  assert.equal(rows.children[0].children[3].textContent,'Operations, Finance');

  find(rows,node=>node.textContent==='Edit').onclick();
  const control = name => find(fields,node=>node.name===name);
  assert.equal(control('unit'),undefined);
  assert.deepEqual(control('department').options.map(o=>o.value),['','1','2']);
  await form.onsubmit({preventDefault(){}});
  assert.equal(calls.length,0);
  control('department').value = '1';
  control('department').onchange();
  assert.deepEqual(control('project').options.map(o=>o.value),['','10']);
  control('project').value = '10';
  await form.onsubmit({preventDefault(){}});
  assert.equal(dialog.open,false);
  assert.equal(calls[0][0],'save_functional_assignment');
  assert.equal(calls[0][1].p_unit,null);
  assert.equal(calls[0][1].p_department,'1');
  assert.equal(calls[0][1].p_project,'10');
  get('pras-functional-add').onclick();
  control('company').value = 'company-a';
  control('company').onchange();
  assert.deepEqual(control('department').options.map(o=>o.value),['','1','2','3']);
});

test('legacy units and center links open the native Departments setup', () => {
  for (const [hash,route] of [['#system/units','departments'],['#system/centers','departments']]) {
    const {document,get} = fixture();
    const registers = [];
    get('pras-master-data').addEventListener('pras-register',event=>registers.push(event.detail));
    vm.runInNewContext(source('pras-stage-nav.js'),{
      document,location:{hash},history:{replaceState(){}},CustomEvent,URLSearchParams,window:{addEventListener(){}},
      MutationObserver:class {observe(){}},
    });
    assert.equal(get('pras-stages').dataset.prasSection,route);
    const buttons = get('pras-section-nav').children.map(button=>button.textContent);
    assert.ok(!buttons.includes('Management Units') && !buttons.includes('Cost Centers'));
    assert.equal(registers[0],'departments');
    assert.equal(get('pras-native-organization').hasAttribute('data-pras-off'),false);
  }
});

test('bank movements include beneficiary maintenance and final approval has its own movement', () => {
  const {document,get} = fixture();
  get('payment-finance-queue').dataset.reviewStage = 'final';
  vm.runInNewContext(source('pras-stage-nav.js'), {
    document,location:{hash:'#handoff/payees'},history:{replaceState(){}},CustomEvent,
    MutationObserver:class {observe(){}},
  });
  assert.equal(get('pras-stages').dataset.prasSection,'payees');
  assert.equal(get('beneficiary-registry').hasAttribute('data-pras-off'),false);
  assert.equal(get('bank-queue').hasAttribute('data-pras-off'),false);
  const final = get('pras-movements').children.find(button=>button.textContent==='Final Approver');
  assert.ok(final);
  final.onclick();
  assert.equal(get('pras-stages').dataset.prasStage,'final');
  assert.equal(get('payment-finance-queue').hasAttribute('data-pras-off'),false);
});

test('language and Back preserve the previous PRAS section', () => {
  const prefs = new Map(), redirects=[];
  const localStorage = {getItem:key=>prefs.get(key),setItem:(key,value)=>prefs.set(key,value)};
  function mount(){
    const {document,get} = fixture();
    vm.runInNewContext(source('pras-stage-nav.js'), {
      document,localStorage,location:{hash:'#handoff/payees',assign:url=>redirects.push(url)},history:{replaceState(){}},CustomEvent,
      MutationObserver:class {observe(){}},
    });
    return get;
  }
  const get = mount();
  assert.equal(get('pras-stage-heading').textContent,'Bank Transactions');
  assert.equal(get('pras-language').textContent,'العربية');
  get('pras-language').onclick();
  assert.equal(get('pras-stage-heading').textContent,'حركات البنوك');
  assert.equal(get('pras-movements').dir,'rtl');
  assert.equal(get('pras-stages').dataset.prasSection,'payees');
  assert.equal(mount()('pras-stage-heading').textContent,'حركات البنوك');
  get('pras-language').onclick();
  assert.equal(get('pras-movements').dir,'ltr');
  const click = (id,text) => get(id).children.find(button=>!button.hidden && button.textContent===text).onclick();
  click('pras-section-nav','Allocate Funds');
  click('pras-movements','Reports');
  assert.equal(get('pras-stages').dataset.prasStage,'reports');
  get('pras-back').onclick();
  assert.equal(get('pras-stages').dataset.prasSection,'allocation');
  get('pras-back').onclick();
  assert.equal(get('pras-stages').dataset.prasSection,'payees');
  get('pras-back').onclick();
  assert.deepEqual(redirects,['./']);
});
