(() => {
 'use strict';
 // Share in-flight lookups for revision groups and report openings. Bound queue
 // enrichment so large pricing queues do not make a burst of RPC requests.
 function create(load){
  const pending=new Map(),jobs=[];
  let active=0;
  function drain(){
   while(active<6&&jobs.length){
    const job=jobs.shift();
    active++;
    Promise.resolve().then(()=>load(job.id)).then(job.resolve,()=>{
     if(pending.get(job.key)===job.result)pending.delete(job.key);
     job.resolve(null);
    }).finally(()=>{active--;drain();});
   }
  }
  const get = id=>{
   const key=String(id??'');
   if(!key)return Promise.resolve(null);
   if(!pending.has(key)){
    let resolve;
    const result=new Promise(done=>{resolve=done;});
    pending.set(key,result);
    jobs.push({id,key,resolve,result});
    drain();
   }
   return pending.get(key);
  };
  get.clear=()=>pending.clear();
  return get;
 }
 function summary(context){
  if(!context)return '';
  return [['Project',context.project],['Customer',context.customer],['Client Purchase Request',context.client_request]]
   .filter(([,value])=>value).map(([label,value])=>label+': '+value).join(' | ');
 }
 function append(container,get,id){
  const details=document.createElement('small');
  details.className='pricing-queue-context';
  details.style.cssText='color:#465c72;font-size:.875rem;font-weight:400;overflow-wrap:anywhere';
  details.hidden=true;
  container.append(details);
  void get(id).then(context=>{
   if(!details.isConnected)return;
   details.textContent=summary(context);
   details.hidden=!details.textContent;
   if(!details.hidden)details.style.display='block';
  });
 }
 window.PricingQueueContext=Object.freeze({create,summary,append});
})();
