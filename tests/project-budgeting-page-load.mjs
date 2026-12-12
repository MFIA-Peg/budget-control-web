import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {Script} from 'node:vm';
const html=readFileSync(new URL('../project-budgeting.html',import.meta.url),'utf8');
const script=html.match(/<script>([\s\S]*?)<\/script>/)[1];
new Script(script);
const read=liveRpc=>new Function('liveRpc',script.slice(script.indexOf('async function fetchBudgets'),script.indexOf('async function bootLive'))+'\nreturn fetchBudgets;')(liveRpc);
const records=Array.from({length:120},(_,index)=>({id:String(index+1),gross:index+1}));
function page(after,limit){
 const offset=Number(after||0);
 const rows=records.slice(offset,offset+limit);
 return {records:rows,after:rows.length===limit?rows.at(-1).id:null};
}
await test('large register loads all 120 rows in three requests',async()=>{
 const sizes=[];
 const result=await read(async(name,{p_after,p_limit})=>{
  assert.equal(name,'project_budget_list');sizes.push(p_limit);
  return page(p_after,p_limit);
 })();
 assert.deepEqual(sizes,[50,50,50]);
 assert.deepEqual(result,records);
});
await test('a gateway size failure retries the same cursor with 25 rows',async()=>{
 const calls=[];
 const result=await read(async(_,{p_after,p_limit})=>{
  calls.push([p_after,p_limit]);
  if(p_after==='50'&&p_limit===50)throw Object.assign(Error('Fixture gateway failure'),{status:413});
  return page(p_after,p_limit);
 })();
 assert.deepEqual(calls,[[null,50],['50',50],['50',25],['75',25],['100',25]]);
 assert.deepEqual(result,records);
});
await test('malformed responses and repeated cursors never return partial totals',async()=>{
 await assert.rejects(read(async()=>({records:[records[0]],after:'1'}))(),/could not advance/);
 await assert.rejects(read(async()=>null)(),/Could not load the complete/);
});