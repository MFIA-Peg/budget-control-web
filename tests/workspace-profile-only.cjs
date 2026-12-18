const assert = require('node:assert/strict');
const fs = require('node:fs');
const { stripTypeScriptTypes } = require('node:module');
const vm = require('node:vm');
const crypto = require('node:crypto').webcrypto;
let handler;
let permitted = true;
const calls = [];
const ResponseJson = x => Response.json(x);
const source = fs.readFileSync('supabase/functions/user-admin/index.ts','utf8')
  .replace(/^import .*\n/, '').replace(/Deno\.env\.get\(("SUPABASE_[A-Z_]+")\)!/g, 'Deno.env.get($1)');
vm.runInNewContext(stripTypeScriptTypes(source), {
  Deno: {env: {get: key => key === 'USER_ADMIN_ALLOWED_ORIGINS' ? '' : 'https://fixture.invalid'}, serve: fn => handler = fn},
  Response, Headers, TextDecoder, TextEncoder, Uint8Array, AbortSignal, DOMException, crypto, console,
  fetch: async (url, opts) => {
    calls.push([url, opts.body && JSON.parse(opts.body)]);
    if (url.endsWith('/auth/v1/user')) return ResponseJson({id:'caller'});
    if (url.endsWith('budget_v2_can_manage_users')) return ResponseJson(permitted);
    if (url.endsWith('/auth/v1/admin/users')) return ResponseJson({id:'created-fixture'});
    if (url.includes('budget_v2_provision_auth_')) return ResponseJson(null);
    throw new Error('Unexpected upstream: ' + url);
  },
});
async function invoke(payload) {
  calls.length = 0;
  return handler(new Request('https://fixture.invalid',{method:'POST',headers:{Authorization:'Bearer fixture'},body:JSON.stringify(payload)}));
}
(async () => {
  const profile = {action:'create_profile_only',username:'مستخدم للتجربة',email:'fixture@example.invalid',address:'  Example street  '};
  permitted = false;
  assert.equal((await invoke(profile)).status,403);
  assert.equal(calls.length,2);
  permitted = true;
  assert.equal((await invoke({...profile,system_admin:true})).status,400);
  assert.equal(calls.length,2);
  const res = await invoke(profile);
  assert.equal(res.status,200);
  assert.equal(res.headers.get('cache-control'),'no-store');
  const auth = calls[2][1];
  assert.equal(auth.user_metadata.display_name,profile.username);
  assert.equal(JSON.stringify(auth).includes('Example street'),false);
  assert.equal(auth.app_metadata.workspace_first_login_pending,true);
  assert.equal(auth.password,(await res.json()).temporary_password);
  assert.match(auth.password,/^(?=.*[A-Z])(?=.*[a-z])(?=.*[0-9])(?=.*[!@#$%&*?]).{8}$/);
  assert.match(calls[3][0],/budget_v2_provision_auth_profile$/);
  assert.deepEqual(calls[3][1],{p_user_id:'created-fixture',p_username:profile.username,p_address:'Example street'});
  assert.equal((await invoke({...profile, address:null})).status,200);
  assert.equal(calls[3][1].p_address,null);
  assert.equal((await invoke({action:'create_with_temporary_password',username:'old-name',email:profile.email})).status,200);
  assert.match(calls[3][0],/budget_v2_provision_auth_member$/);
  console.log('Mocked Edge profile-only and legacy checks passed');
})().catch(err => { console.error(err);process.exitCode=1; });
