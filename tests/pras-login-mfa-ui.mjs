import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {Script, runInNewContext} from 'node:vm';

const read = name => readFileSync(new URL('../'+name,import.meta.url),'utf8');
const root = read('index.html');
const pages = read('payments-management.html');
assert.equal((root.match(/autocomplete="one-time-code"/g) ?? []).length,1);
assert.doesNotMatch(pages,/one-time-code|Authenticator [Cc]ode|payee-bank-verify/);
for (const [,file] of pages.matchAll(/<script[^>]*src="\.\/([^"?]+)/g)) {
  const js = read(file);
  assert.doesNotMatch(js,/confirmReviewIdentity|one-time-code/);
  new Script(js,{filename:file});
}
for (const [,js] of root.matchAll(/<script>([\s\S]*?)<\/script>/g)) new Script(js,{filename:'index.html'});
const contents=root.slice(root.indexOf("const workspaceMfa ="),root.indexOf("const retrySessionButton="));
const create = () => ({hidden:false,textContent:'',removeAttribute(){},reset(){},
  elements:{code:{value:'012345',focus(){},select(){}}}});
const nodes = new Map();
let state='mfa_required', saved=false, opened=false;
const token={value:'session'};
const calls=[];
const env={session:token,login:create(),byId(id){
  if(!nodes.has(id))nodes.set(id,create());
  return nodes.get(id);
}, rpc:async name=>{assert.equal(name,'pras_touch_session');return {state};},
async request(config,path,payload,method){
  assert.equal(config,token);
  calls.push([path,payload,method]);
  if(path==='/auth/v1/user')return {factors:[{id:'factor',status:'verified',factor_type:'totp'}]};
  if(path.endsWith('/challenge'))return {id:'challenge'};
  if(path.endsWith('/verify'))return {access_token:'new'};
  throw new Error('unexpected request');
},run:async(_button,callback)=>callback(),
saveSession(){saved=true;state='ready';},openSession(){opened=true;return env.openPrasLogin();},showSignIn(){}};
runInNewContext(contents,env);
assert.equal(await env.openPrasLogin(),false);
assert.equal(calls[0][2],'GET');
assert.equal(nodes.get('workspace-mfa-form').hidden,false);
await nodes.get('workspace-mfa-form').onsubmit({preventDefault(){},submitter:{}});
assert.equal(saved,true);
assert.equal(opened,true);
assert.equal(nodes.get('workspace-mfa').hidden,true);
assert.deepEqual(calls.map(call=>call[0]),['/auth/v1/user','/auth/v1/factors/factor/challenge','/auth/v1/factors/factor/verify']);
state='expired';
await assert.rejects(env.openPrasLogin(),error=>error.code==='session_expired');
console.log('PASS initial TOTP challenge, verified session reuse, expired sessions and no authenticator controls in PRAS');
