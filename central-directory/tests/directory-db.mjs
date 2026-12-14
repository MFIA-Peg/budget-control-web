import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {PGlite} from '@electric-sql/pglite';

const db = await PGlite.create();
const user = '10000000-0000-4000-8000-000000000001';
const other = '10000000-0000-4000-8000-000000000002';
const session = '20000000-0000-4000-8000-000000000001';
const department = '30000000-0000-4000-8000-000000000001';
const secondDepartment = '30000000-0000-4000-8000-000000000002';
const project = '40000000-0000-4000-8000-000000000001';

await db.exec(`
  create role anon; create role authenticated;
  create schema auth;
  create table auth.users(id uuid primary key);
  create table auth.sessions(id uuid primary key,user_id uuid references auth.users(id),not_after timestamptz);
  create function auth.uid() returns uuid language sql stable as $$
    select nullif(current_setting('test.uid',true),'')::uuid
  $$;
  create function auth.jwt() returns jsonb language sql stable as $$
    select coalesce(nullif(current_setting('test.jwt',true),'')::jsonb,'{}'::jsonb)
  $$;
  grant usage on schema auth to authenticated;
`);
await db.exec(readFileSync(new URL('../migrations/001_directory.sql',import.meta.url),'utf8'));
await db.query('insert into auth.users values($1),($2)',[user,other]);
await db.query("insert into auth.sessions values($1,$2,now()+interval '1 hour')",[session,user]);
await db.query("insert into public.directory_members values($1,'Test Member',true),($2,'Other Member',true)",[user,other]);
await db.query("insert into public.directory_portal_access values($1,'pras',true),($2,'budget',true)",[user,other]);
await db.query("insert into public.directory_departments(id,portal_code,name) values($1,'pras','Operations'),($2,'pras','Engineering')",[department,secondDepartment]);
await db.query("insert into public.directory_projects(id,portal_code,name) values($1,'pras','Test Project')",[project]);
await db.query("insert into public.directory_project_departments values('pras',$1,$2),('pras',$1,$3)",[project,department,secondDepartment]);
await db.query("insert into public.directory_department_access values($1,'pras',$2)",[user,department]);
await assert.rejects(db.query("insert into public.directory_project_access values($1,'pras',$2,$3)",[user,secondDepartment,project]),{code:'23503'});
await db.query("insert into public.directory_project_access values($1,'pras',$2,$3)",[user,department,project]);
await db.exec('set role authenticated');
await db.query("select set_config('test.uid',$1,false),set_config('test.jwt',$2,false)",[user,JSON.stringify({aal:'aal1',session_id:session})]);
const access = async (portal) => (await db.query('select public.directory_my_portal_access($1) as a',[portal])).rows[0].a;
assert.deepEqual(await access('pras'),{enabled:false});
await db.query("select set_config('test.jwt',$1,false)",[JSON.stringify({aal:'aal2',session_id:session})]);
assert.deepEqual(await access('budget'),{enabled:false});
assert.deepEqual((await access('pras')).projects,[{project_id:project,department_id:department}]);
assert.equal((await db.query('select * from public.directory_members')).rows.length,0);
await assert.rejects(db.query("insert into public.directory_portal_access values($1,'budget',true)",[user]),{code:'42501'});
await db.exec('reset role');
await db.query('insert into directory_private.administrators values($1)',[user]);
await db.exec('set role authenticated');
assert.equal((await db.query('select * from public.directory_members')).rows.length,2);
await db.query("update public.directory_portal_access set enabled=false where member_id=$1 and portal_code='pras'",[user]);
assert.deepEqual(await access('pras'),{enabled:false});
await db.exec('reset role');
await db.query('delete from auth.sessions where id=$1',[session]);
await db.exec('set role authenticated');
assert.equal((await db.query('select * from public.directory_members')).rows.length,0);
console.log('PASS department scope, portal isolation, MFA, administrator access and session revocation');
await db.close();
