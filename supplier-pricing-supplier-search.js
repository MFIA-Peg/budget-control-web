/* Public supplier discovery. Only an explicitly reviewed item name and area leave the portal. */
(() => {
 'use strict';
 let lastArea='',opened=false;
 const clean=(value,max)=>String(value??'').trim().replace(/\s+/gu,' ').slice(0,max);
 const make=(tag,text,cls)=>{
  const el=document.createElement(tag);
  if(text)el.textContent=text;
  if(cls)el.className=cls;
  return el;
 };
 function session(requireFresh=true){
  try{
   const s=JSON.parse(sessionStorage.getItem('budget-v2-session')||'null');
   return s?.token&&(!requireFresh||Number(s.expires)>Date.now())?s:null;
  }catch{return null;}
 }
 async function lookup(query,signal){
  const loggedIn=session();
  if(!loggedIn)return [];
  const response=await fetch('https://intacxurcibujhozrxoq.supabase.co/rest/v1/rpc/budget_v2_pricing_supplier_search_items',{
   method:'POST',signal,headers:{apikey:'sb_publishable_UQW6bMoj2TKdphp7bU9ldw_QzULlU4D',
    Authorization:'Bearer '+loggedIn.token,'Content-Type':'application/json'},
   body:JSON.stringify({p_query:query})
  });
  if(!response.ok)throw Error('Catalog suggestions are unavailable. You can type the public item name.');
  const items=await response.json();
  return Array.isArray(items)?items.filter(value=>typeof value==='string'):[];
 }
 function open({trigger=null}={}){
  if(opened)return;
  const dialog=make('dialog',null,'portal-dialog portal-dialog--record');
  const form=make('form'),header=make('header',null,'portal-dialog__head');
  const h=make('h2','AI Supplier Search');
  h.id='pricing-supplier-search-heading';header.append(h);
  dialog.setAttribute('aria-labelledby',h.id);
  const body=make('div',null,'portal-dialog__content'),fields=make('div',null,'portal-dialog__fields');
  const intro=make('p','Choose an item or type its public name, then enter a city or region. Google AI Mode opens in a new tab. Only the item name and area are shared.');
  function field(label,initial,limit,placeholder){
   const wrapper=make('label',label),input=make('input');
   input.type='text';input.maxLength=limit;input.required=true;input.autocomplete='off';
   input.placeholder=placeholder;input.value=initial;wrapper.append(input);fields.append(wrapper);
   input.addEventListener('input',()=>input.setCustomValidity(''));
   return input;
  }
  const item=field('Public item name','',140,'Type to find an item, e.g. CPVC coupling');
  const area=field('City or region',lastArea,120,'e.g. Dammam, Saudi Arabia');
  const catalog=make('datalist');catalog.id='pricing-search-item-suggestions';item.setAttribute('list',catalog.id);
  const feedback=make('p');feedback.setAttribute('role','status');
  let timer,request;
  item.addEventListener('input',()=>{
   clearTimeout(timer);request?.abort();catalog.replaceChildren();feedback.textContent='';
   const query=clean(item.value,140);
   if(query.length<2)return;
   timer=setTimeout(async()=>{
    const current=new AbortController();request=current;
    try{
     const results=await lookup(query,current.signal);
     if(!dialog.open||current.signal.aborted||clean(item.value,140)!==query)return;
     catalog.replaceChildren(...results.map(name=>new Option(clean(name,140),clean(name,140))));
    }catch(error){if(dialog.open&&!current.signal.aborted)feedback.textContent=error.message;}
   },200);
  });
  const foot=make('div',null,'portal-dialog__foot');
  const close=make('button','Cancel','secondary');close.type='button';close.onclick=()=>dialog.close();
  const search=make('button','Open AI Search Results','portal-dialog__primary');search.type='submit';
  const link=make('a');link.hidden=true;link.target='_blank';link.rel='noopener noreferrer';link.referrerPolicy='no-referrer';
  body.append(intro,fields,catalog,feedback);foot.append(close,search,link);form.append(header,body,foot);dialog.append(form);document.body.append(dialog);
  dialog.addEventListener('close',()=>{
   opened=false;clearTimeout(timer);request?.abort();dialog.remove();if(trigger?.isConnected)trigger.focus();
  },{once:true});
  form.addEventListener('submit',event=>{
   event.preventDefault();
   const name=clean(item.value,140),region=clean(area.value,120);
   if(!name||!region){
    const missing=name?area:item;missing.setCustomValidity(name?'Enter a city or region.':'Enter a public item name.');
    missing.reportValidity();return;
   }
   const target=new URL('https://www.google.com/search');
   target.searchParams.set('udm','50');
   target.searchParams.set('q','Find possible suppliers or distributors for this item: '+name+
    '. Geographic area: '+region+'. Include source links for each suggested business. Do not assume stock or pricing.');
   lastArea=region;link.href=target.href;link.click();dialog.close();
  });
  try{dialog.showModal();opened=true;item.focus();}
  catch(error){dialog.remove();throw error;}
 }
 function install(){
  if(!session(false))return;
  const header=document.querySelector('body > header')||document.querySelector('body > main > section > .report-toolbar .actions');
  if(!header)return;
  header.classList.add('has-ai-supplier-search');
  const style=make('style');
  style.textContent='@media(max-width:720px){body>header.has-ai-supplier-search{flex-wrap:wrap;gap:.55rem}body>header.has-ai-supplier-search>[data-ai-supplier-search]{flex:none;max-width:100%}}';
  document.head.append(style);
  const bars=[header,...document.querySelectorAll('#tender-dialog .entry-actions,#comparison-dialog .dialog-heading .decision-actions')];
  for(const bar of bars){
   if(bar.querySelector('[data-ai-supplier-search]'))continue;
   const button=make('button','AI Supplier Search','secondary');
   button.type='button';button.dataset.aiSupplierSearch='';
   button.style.cssText='background:#fff;color:#153a58;border:1px solid #9db9ce;border-radius:.45rem;padding:.42rem .68rem;font-weight:650;white-space:nowrap;cursor:pointer';
   button.addEventListener('click',()=>open({trigger:button}));
   bar.append(button);
  }
 }
 if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',install,{once:true});else install();
 globalThis.SupplierPricingSupplierSearch=Object.freeze({open});
})();
