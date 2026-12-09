/* Public supplier discovery only. Never copy quote, project, supplier-list or customer data. */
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
 function open({publicName='',trigger=null}={}){
  if(opened)return;
  const dialog=make('dialog',null,'portal-dialog portal-dialog--record');
  const form=make('form'),header=make('header',null,'portal-dialog__head');
  const h=make('h2','Find Suppliers by Area');
  h.id='pricing-supplier-search-heading';header.append(h);
  dialog.setAttribute('aria-labelledby',h.id);
  const body=make('div',null,'portal-dialog__content'),fields=make('div',null,'portal-dialog__fields');
  const intro=make('p','Check the public item name and enter a city or region. Only these two fields are sent to the web search. Results open in a new tab.');
  function field(label,initial,limit,placeholder){
   const wrapper=make('label',label),input=make('input');
   input.type='text';input.maxLength=limit;input.required=true;input.autocomplete='off';
   input.placeholder=placeholder;input.value=initial;wrapper.append(input);fields.append(wrapper);
   input.addEventListener('input',()=>input.setCustomValidity(''));
   return input;
  }
  const item=field('Public item name',clean(String(publicName).split(/\r?\n/u)[0],140),140,'e.g. CPVC pipe coupling');
  const area=field('City or region',lastArea,120,'e.g. Dammam, Saudi Arabia');
  const foot=make('div',null,'portal-dialog__foot');
  const close=make('button','Cancel','secondary');close.type='button';close.onclick=()=>dialog.close();
  const search=make('button','Open Search Results','portal-dialog__primary');search.type='submit';
  const link=make('a');link.hidden=true;link.target='_blank';link.rel='noopener noreferrer';link.referrerPolicy='no-referrer';
  body.append(intro,fields);foot.append(close,search,link);form.append(header,body,foot);dialog.append(form);document.body.append(dialog);
  dialog.addEventListener('close',()=>{opened=false;dialog.remove();if(trigger?.isConnected)trigger.focus();},{once:true});
  form.addEventListener('submit',event=>{
   event.preventDefault();
   const name=clean(item.value,140),region=clean(area.value,120);
   if(!name||!region){
    const missing=name?area:item;missing.setCustomValidity(name?'Enter a city or region.':'Enter a public item name.');
    missing.reportValidity();return;
   }
   const target=new URL('https://www.google.com/search');
   target.searchParams.set('q',name+' '+region+' (supplier OR distributor OR مورد OR موزع)');
   lastArea=region;link.href=target.href;link.click();dialog.close();
  });
  try{dialog.showModal();opened=true;(item.value?area:item).focus();}
  catch(error){dialog.remove();throw error;}
 }
 globalThis.SupplierPricingSupplierSearch=Object.freeze({open});
})();
