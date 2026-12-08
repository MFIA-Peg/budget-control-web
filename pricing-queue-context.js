(() => {
 'use strict';
 // Share in-flight lookups for revision groups and report openings. Bound queue
 // enrichment so large technical queues do not make a burst of RPC requests.
 function create(load){
  const pending=new Map(),jobs=[];
  let active=0;
  function drain(){
   while(active<6&&jobs.length){
    const job=jobs.shift();
    active++;
    Promise.resolve().then(()=>load(job.id)).then(job.resolve,()=>{
     pending.delete(job.key);
     job.resolve(null);
    }).finally(()=>{active--;drain();});
   }
  }
  return id=>{
   const key=String(id??'');
   if(!key)return Promise.resolve(null);
   if(!pending.has(key)){
    let resolve;
    const result=new Promise(done=>{resolve=done;});
    pending.set(key,result);
    jobs.push({id,key,resolve});
    drain();
   }
   return pending.get(key);
  };
 }
 function summary(context){
  if(!context)return '';
  return [['Project',context.project],['Customer',context.customer],['Client Purchase Request',context.client_request]]
   .filter(([,value])=>value).map(([label,value])=>label+': '+value).join(' | ');
 }
 window.PricingQueueContext=Object.freeze({create,summary});
})();
