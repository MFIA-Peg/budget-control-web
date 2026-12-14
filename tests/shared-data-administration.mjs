import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
const home=readFileSync('index.html','utf8');
const users=readFileSync('user-admin.html','utf8');
const payments=readFileSync('payments-management.html','utf8');
const nav=readFileSync('pras-stage-nav.js','utf8');
for (const source of [home,users,payments]) {
  for (const inline of source.matchAll(/<script>([\s\S]+?)<\/script>/g)) new vm.Script(inline[1]);
}
new vm.Script(nav);
assert.match(users, /\['pras','shared'\]\.includes\(userAdministrationEmbed\)/);
assert.match(users, /register=user-assignments/);
assert.match(payments, /href="\.\/\?view=shared-data&amp;register=users"/);
assert.doesNotMatch(payments, /id="pras-users-frame"/);
assert.match(nav, /section==='users'/);
assert.match(nav, /embeddedAssignments \|\| section\.key==='assignments'/);
assert.doesNotMatch(home, /id="admin-module"/);
const nodes=new Map();
const byId=id=>{
  if(!nodes.has(id))nodes.set(id,{
    hidden:false,dataset:{},children:[],querySelectorAll(){return[]},
    setAttribute(){},hasAttribute(key){return !!this[key]},removeAttribute(key){delete this[key]}
  });
  return nodes.get(id);
};
const location={href:'https://fixture.invalid/?view=shared-data'};
const history={replaceState(_state,_title,url){location.href=String(url)}};
const box={byId,location,history,URL,currentAccess:{system_admin:true},sharedRegisterRequest:0,sharedAddLabels:{}};
vm.createContext(box);
const a=home.indexOf('function setSharedView');
const b=home.indexOf('function openSharedPurchaseHistory',a);
assert.ok(a>=0&&b>a);
vm.runInContext(home.slice(a,b),box);
vm.runInContext('openSharedUsers()',box);
assert.equal(byId('shared-users-view').hidden,false);
assert.equal(new URL(location.href).searchParams.get('register'),'users');
assert.match(byId('shared-users-frame').src,/user-admin\.html\?embed=shared/);
vm.runInContext('openSharedAssignments()',box);
assert.equal(byId('shared-users-view').hidden,true);
assert.equal(byId('shared-assignment-view').hidden,false);
assert.match(byId('shared-assignment-frame').src,/embed=shared-assignments#system\/assignments$/);
byId('shared-assignment-back').onclick();
assert.equal(byId('shared-assignment-frame').src,undefined);
assert.equal(byId('shared-users-view').hidden,false);
box.currentAccess={finance_admin:true,system_admin:false};
vm.runInContext('openSharedAssignments()',box);
assert.equal(byId('shared-assignment-frame').src,undefined);
assert.equal(byId('shared-users-view').hidden,false);
box.currentAccess={};
byId('shared-users-frame').removeAttribute('src');
vm.runInContext('openSharedUsers()',box);
assert.equal(byId('shared-users-frame').src,undefined);
console.log('PASS Shared Data navigation, administrator access and embedded assignment return');
