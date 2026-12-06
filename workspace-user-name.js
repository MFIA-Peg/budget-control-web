(() => {
 'use strict';
 const badge=document.querySelector('[data-workspace-user]');
 if(!badge)return;
 const label=badge.querySelector('strong');
 const css=document.createElement('style');
 css.textContent='[data-workspace-user]{display:inline-flex;gap:.35em;align-items:baseline;min-width:0;max-width:min(15rem,100%);margin-inline-end:.65rem;font-size:12px;line-height:1.3}[data-workspace-user][hidden]{display:none!important}[data-workspace-user] strong{overflow-wrap:anywhere}';
 document.head.append(css);
 const endpoint='https://intacxurcibujhozrxoq.supabase.co/rest/v1/rpc/budget_v2_current_user_name';
 const key='sb_publishable_UQW6bMoj2TKdphp7bU9ldw_QzULlU4D';
 function session(){
  try{return JSON.parse(sessionStorage.getItem('budget-v2-session')||'null');}catch{return null;}
 }
 let latest=0,loaded=null,timer;
 async function refresh(retry=0){
  clearTimeout(timer);
  const current=session(),token=current?.token;
  if(token&&loaded===token)return;
  const request=++latest;
  badge.hidden=true;label.textContent='';loaded=null;
  if(!token)return;
  const retryLater=()=>{if(request===latest&&retry<3)timer=setTimeout(()=>refresh(retry+1),450*(retry+1));};
  if(Number(current.expires)<=Date.now()+30000){retryLater();return;}
  try{
   const result=await fetch(endpoint,{method:'POST',cache:'no-store',headers:{apikey:key,Authorization:'Bearer '+token,'Content-Type':'application/json'},body:'{}'});
   if(request!==latest)return;
   if(session()?.token!==token){void refresh();return;}
   if(!result.ok){if(result.status!==404)retryLater();return;}
   const name=await result.json();
   if(request!==latest||session()?.token!==token)return;
   loaded=token;
   if(typeof name==='string'&&name.trim()){label.textContent=name;badge.hidden=false;}
  }catch{retryLater();}
 }
 window.addEventListener('workspace-session-change',()=>refresh());
 window.addEventListener('pageshow',()=>{if(!loaded||session()?.token!==loaded)void refresh();});
 void refresh();
})();
