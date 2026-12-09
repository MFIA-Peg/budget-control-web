import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
class Control {
  constructor(tag) {
    this.tag=tag;this.children=[];this.listeners={};this.attrs={};this.dataset={};
    this.value='';this.textContent='';this.isConnected=true;
  }
  append(...children) {this.children.push(...children);}
  replaceChildren(...children) {this.children=children;}
  setAttribute(k,v){this.attrs[k]=v;}
  removeAttribute(k){delete this.attrs[k];}
  addEventListener(k,f){this.listeners[k]=f;}
  focus(){this.focused=true;}
  remove(){this.isConnected=false;}
  showModal(){this.open=true;}
  close(){this.open=false;return this.listeners.close();}
  setCustomValidity(message){this.validationMessage=message;}
  reportValidity(){return !this.validationMessage;}
  async emit(type) {
    const event={preventDefault(){this.defaultPrevented=true;}};
    await this.listeners[type](event);
    return event;
  }
  all(predicate){return [this,...this.children.flatMap(c=>c.all(predicate))].filter(predicate);}
}
class Option extends Control {constructor(text,value){super('option');this.textContent=text;this.value=String(value);}}
const body=new Control('body'), trigger=new Control('button');
const sandbox={document:{body,activeElement:trigger,createElement:tag=>new Control(tag)},Option};
const content=process.env.MASTER_MODULE_SOURCE ?? fs.readFileSync(new URL('../supplier-pricing-new-master.js',import.meta.url),'utf8');
vm.runInNewContext(content,sandbox);
const {open}=sandbox.SupplierPricingNewMaster;
const find=(dialog,key,value)=>dialog.all(c=>c[key]===value)[0];
const dialog=()=>body.children.at(-1);
const fields=Object.create(null);
const result=open({
  kind:'item',trigger,initial:{description:'Unlisted item',unit:'PCS'},
  groups:[{id:1,name:'Main 1'},{id:2,name:'Sub 1',parent_group_id:1},{id:3,name:'Main 2'},{id:4,name:'Sub 2',parent_group_id:3}],
  onSave(record){Object.assign(fields,record);return Promise.resolve(true);}
});
const item=dialog(), itemForm=find(item,'tag','form'), itemCode=find(item,'name','item_code');
assert.equal(find(item,'name','description').value,'Unlisted item');
assert.equal(find(item,'name','unit').value,'PCS');
assert.equal(itemCode.required,true);
await itemForm.emit('submit');
assert.equal(item.open,true);
assert.match(itemCode.validationMessage,/is required/);
assert.equal(fields.item_code,undefined);
itemCode.value=' NEW-CODE ';await itemCode.emit('input');
const main=find(item,'name','main_group_id'),sub=find(item,'name','sub_group_id');
main.value='1';await main.emit('change');
sub.value='2';main.value='3';await main.emit('change');
assert.equal(sub.value,'');
assert.deepEqual(sub.children.map(x=>x.value),['','4']);
sub.value='4';await itemForm.emit('submit');
assert.equal(JSON.parse(JSON.stringify(await result)).item_code,'NEW-CODE');
assert.equal(fields.main_group_id,'3');
assert.equal(fields.sub_group_id,'4');
assert.equal(trigger.focused,true);
let attempts=0;let release;
const pending = open({kind:'supplier',initial:{name:'  New Supplier  '},onSave(data){
  ++attempts;
  assert.equal(data.name,'New Supplier');
  if(attempts===1) throw new Error('The supplier already exists.');
  return new Promise(r=>{release=r;});
}});
const supplier=dialog(), supplierForm=find(supplier,'tag','form');
assert.equal(find(supplier,'name','phone').type,'tel');
assert.equal(find(supplier,'name','email').type,'email');
await supplierForm.emit('submit');
assert.equal(supplier.open,true);
assert.equal(find(supplier,'className','portal-dialog__feedback').textContent,'The supplier already exists.');
find(supplier,'name','email').value='buyer@example.test';
const inFlight=supplierForm.emit('submit');
assert.equal(find(supplier,'type','submit').disabled,true);
const escape=await supplier.emit('cancel');assert.equal(escape.defaultPrevented,true);
await supplierForm.emit('submit');assert.equal(attempts,2);
release(true);
await inFlight;
assert.equal((await pending).email,'buyer@example.test');
assert.equal(supplier.isConnected,false);
let saved=false;
const canceled=open({kind:'supplier',initial:{name:'Original draft'},onSave(){saved=true;}});
const last=dialog();find(last,'type','button').emit('click');
assert.equal(await canceled,null);
assert.equal(saved,false);
console.log('PASS: new master dialog preserves prefill, validates required fields, filters groups, recovers from save errors, and does not write on cancellation.');
