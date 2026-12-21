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
 // Presentation-only cache: exact session token fingerprint, short lifetime, never grants authority.
 const cacheKey='workspace-user-display-cache-v2',cacheTtl=120000;
 let flights=new Map();
 try{if(window.top.location.origin===window.location.origin){window.top.__workspaceDisplayNameFlightsV2??=new Map();flights=window.top.__workspaceDisplayNameFlightsV2;}}catch{}
 async function fingerprint(token){
  try{return Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(token))),v=>v.toString(16).padStart(2,'0')).join('');}catch{return null;}
 }
 function cachedName(id){
  try{const v=JSON.parse(sessionStorage.getItem(cacheKey)||'null');return v?.id===id&&id&&v.until>Date.now()&&typeof v.name==='string'?v.name:null;}catch{return null;}
 }
 async function fetchName(token,id,current){
  if(id){const cached=cachedName(id);if(cached!==null)return cached;}
  // Same origin frames share one in-flight fetch; no token is copied to persistent cache.
  if(id&&flights.has(id))return flights.get(id);
  const pending=(async()=>{
   const result=await fetch(endpoint,{method:'POST',cache:'no-store',headers:{apikey:key,Authorization:'Bearer '+token,'Content-Type':'application/json'},body:'{}'});
   if(!result.ok)throw Object.assign(Error('Display name unavailable'),{status:result.status});
   const name=await result.json();
   if(id&&session()?.token===token&&typeof name==='string')try{sessionStorage.setItem(cacheKey,JSON.stringify({id,name,until:Math.min(Date.now()+cacheTtl,Number(current.expires))}));}catch{}
   return name;
  })();
  if(id)flights.set(id,pending);
  try{return await pending;}finally{if(id&&flights.get(id)===pending)flights.delete(id);}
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
   const id=await fingerprint(token);
   if(request!==latest||session()?.token!==token)return;
   const name=await fetchName(token,id,current);
   if(request!==latest||session()?.token!==token)return;
   loaded=token;
   if(typeof name==='string'&&name.trim()){label.textContent=name;badge.hidden=false;}
  }catch(error){if(error?.status!==404)retryLater();}
 }
 window.addEventListener('workspace-session-change',()=>refresh());
 window.addEventListener('pageshow',()=>{if(!loaded||session()?.token!==loaded)void refresh();});
 void refresh();
})();
