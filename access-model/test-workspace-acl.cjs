const { PGlite } = require('@electric-sql/pglite');
const fs = require('node:fs');
const assert = require('node:assert/strict');
(async()=>{
 const db=new PGlite();
 const admin='00000000-0000-4000-8000-000000000001', user='00000000-0000-4000-8000-000000000002';
 await db.exec(`
 create role anon; create role authenticated;
 create schema auth; create schema budget_v2;
 create table auth.users(id uuid primary key);
 create function auth.uid() returns uuid language sql stable as $$select current_setting('fixture.actor',true)::uuid$$;
 create table budget_v2.members(user_id uuid primary key,active boolean,removed_at timestamptz,system_admin boolean);
 create table budget_v2.departments(id bigint primary key);
 insert into auth.users values ('${admin}'),('${user}');
 insert into budget_v2.members values ('${admin}',true,null,true),('${user}',true,null,false);
 insert into budget_v2.departments values (1),(2);
 `);
 await db.exec(fs.readFileSync(__dirname+'/workspace-acl-staging.sql','utf8'));
 const actor=async id=>db.query("select set_config('fixture.actor',$1,false)",[id]);
 const save=async(tree,rev)=>db.query('select public.workspace_acl_save($1,$2,$3::jsonb) as revision',[user,rev,JSON.stringify(tree)]);
 const check=async(dept,portal,action)=>assert.equal((await db.query('select workspace_acl.allows($1,$2,$3) as allowed',[dept,portal,action])).rows[0].allowed,true);
 const deny=async(dept,portal,action)=>assert.equal((await db.query('select workspace_acl.allows($1,$2,$3) as allowed',[dept,portal,action])).rows[0].allowed,false);
 const creator=permissions=>({id:'creator',permissions});
 const tree=[{id:'1',portals:[{id:'budget',roles:[creator(['add','edit'])]},{id:'pricing',roles:[creator(['add'])]}]},
  {id:'2',portals:[{id:'budget',roles:[creator(['view'])]}]}];
 await actor(admin);
 await db.exec('set role authenticated');
 const first=await save(tree,0);
 assert.equal(Number(first.rows[0].revision),1);
 const read=await db.query("select public.workspace_acl_read($1)->'tree' as tree",[user]);
 assert.deepEqual(read.rows[0].tree,tree);
 await assert.rejects(save(tree,0),{code:'40001'});
 await assert.rejects(save([{id:'99',portals:[]}],1),{code:'22023'});
 await actor(user);
 await assert.rejects(save(tree,1),{code:'42501'});
 await assert.rejects(db.query('select public.workspace_acl_read($1)',[user]),{code:'42501'});
 await db.exec('reset role');
 await check(1,'budget','add');
 await check(1,'budget','edit');
 await check(1,'pricing','add');
 await deny(1,'pricing','edit');
 await deny(2,'pricing','add');
 await check(2,'budget','view');
 await deny(2,'budget','add');
 // Isolated business adapter demonstrator. Existing portal endpoints remain unmodified.
 await db.exec(`create table public.fixture_comparisons(department bigint, title text);
 create function public.fixture_create_comparison(p_department bigint,p_title text)
 returns void language plpgsql security definer set search_path='' as $$
 begin
  if not workspace_acl.allows(p_department,'pricing','add') then
   raise exception 'Permission denied' using errcode='42501';
  end if;
  insert into public.fixture_comparisons values(p_department,p_title);
 end $$;
 create function public.fixture_edit_comparison(p_title text)
 returns void language plpgsql security definer set search_path='' as $$
 declare scope bigint;
 begin
  select department into strict scope from public.fixture_comparisons where title=p_title for update;
  if not workspace_acl.allows(scope,'pricing','edit') then
   raise exception 'Permission denied' using errcode='42501';
  end if;
  update public.fixture_comparisons set title='edited' where title=p_title;
 end $$;
 revoke all on function public.fixture_create_comparison(bigint,text),public.fixture_edit_comparison(text) from public;
 grant execute on function public.fixture_create_comparison(bigint,text),public.fixture_edit_comparison(text) to authenticated;`);
 await db.exec('set role authenticated');
 await db.query("select public.fixture_create_comparison(1,'test')");
 await assert.rejects(db.query("select public.fixture_edit_comparison('test')"),{code:'42501'});
 await assert.rejects(db.query("select public.fixture_create_comparison(2,'wrong department')"),{code:'42501'});
 await actor(admin);
 tree[0].portals.pop();
 await save(tree,1);
 await actor(user);
 await assert.rejects(db.query("select public.fixture_create_comparison(1,'disabled')"),{code:'42501'});
 await db.exec('reset role');
 await deny(1,'pricing','add');
 await check(1,'budget','edit');
 await check(2,'budget','view');
 console.log('PASS: readback, stale revision, administrator boundary, pricing add without edit, department isolation, and portal disable isolation.');
 await db.close();
})().catch(error=>{console.error(error.message,error.code,error.where,error.internalQuery);process.exit(1);process.exitCode=1;});
