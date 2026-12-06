(() => {
 const handlers = new Set();
 const hasOwn = (o, key) => Object.prototype.hasOwnProperty.call(o, key);
 let pendingPrompt = null;
 const node = (tag, text) => {
  const result = document.createElement(tag);
  if(text) result.textContent = text;
  return result;
 };
 function confirmClose(save) {
  if(pendingPrompt) return pendingPrompt;
  const dialog = node('dialog'), heading = node('h2','Save changes before closing?');
  heading.id = 'comparison-save-changes-title';
  dialog.setAttribute('aria-labelledby',heading.id);
  dialog.style.cssText = 'width:min(440px,calc(100% - 28px));box-sizing:border-box;border:1px solid #a9bed1;border-radius:12px;padding:1rem;color:#182a3e;background:white';
  const text = node('p','This comparison has changes that have not been sent. Do you want to save them as a draft?');
  const buttons = node('div'); buttons.style.cssText='display:flex;gap:.5rem;flex-wrap:wrap';
  const saveButton=node('button','Save Draft'), discard=node('button','Close Without Saving'), cancel=node('button','Keep Editing');
  const status=node('p');status.setAttribute('role','status');
  for(const button of [saveButton,discard,cancel]){button.type='button';buttons.append(button);}
  dialog.append(heading,text,buttons,status);document.body.append(dialog);
  pendingPrompt = new Promise(resolve=>{
   let choice=false, busy=false;
   cancel.onclick=()=>dialog.close();
   discard.onclick=()=>{choice='discard';dialog.close();};
   dialog.addEventListener('cancel',e=>{if(busy)e.preventDefault();});
   saveButton.onclick=async()=>{
    busy=true;for(const button of buttons.children)button.disabled=true;
    status.textContent='Saving draft…';
    try{await save();choice='save';dialog.close();}
    catch(error){status.textContent=error?.message||'Could not save the draft. Your changes are still open.';}
    finally{busy=false;for(const button of buttons.children)button.disabled=false;}
   };
   dialog.addEventListener('close',()=>{dialog.remove();pendingPrompt=null;resolve(choice);},{once:true});
   dialog.showModal();cancel.focus();
  });
  return pendingPrompt;
 }
 function create({rpc,key}) {
  const fields=new Map();
  let detached=false,restoring=null,persisted=Object.create(null);
  function bind(key,control) {
   fields.set(key,{control,initial:control.value,saved:control.value});
   return ()=>{fields.delete(key);delete persisted[key];};
  }
  const dirty=()=>!detached&&[...fields.values()].some(f=>f.control.value!==f.saved);
  const api={dirty,bind,
   restore(){
    if(restoring)return restoring;
    restoring=restoreFields().finally(()=>{restoring=null;});
    return restoring;
   },
   async save(){
    if(restoring)await restoring;
    const payload=Object.assign(Object.create(null),persisted),snapshot=[];
    for(const [id,f] of fields){
     snapshot.push([f,f.control.value]);
     if(f.control.value!==f.initial)payload[id]=f.control.value;
     else delete payload[id];
    }
    await rpc({p_key:key,p_action:'save',p_payload:payload});
    persisted=payload;
    for(const [f,value] of snapshot)f.saved=value;
   },
   async close(closeView){
    const choice=!dirty()?'clean':await confirmClose(api.save);
    if(!choice||detached)return false;
    closeView();return true;
   },
   dispose(){detached=true;fields.clear();handlers.delete(dirty);},
   clear(){return rpc({p_key:key,p_action:'delete'}).catch(()=>{});}
  };
  async function restoreFields(){
    const result=await rpc({p_key:key,p_action:'read'});
    if(detached||!result||typeof result!=='object')return;
    persisted=Object.assign(Object.create(null),result);
    for(const [id,{control,initial}] of fields){
     const field=fields.get(id);
     if(!hasOwn(result,id)||typeof result[id]!=='string')continue;
     const value=result[id];
     if(control.tagName==='SELECT'&&![...control.options].some(o=>o.value===value))continue;
     field.saved=value;
     // Do not overwrite newer on-screen changes made while the request was in flight.
     if(control.value!==initial)continue;
     control.value=value;
     if(control.value===value){
      control.dispatchEvent(new Event('input',{bubbles:true}));
      control.dispatchEvent(new Event('change',{bubbles:true}));
     }else field.saved=initial;
    }
  }
  handlers.add(dirty);
  return api;
 }
 window.addEventListener('beforeunload',event=>{
  if([...handlers].some(dirty=>dirty())){event.preventDefault();event.returnValue='';}
 });
 globalThis.ComparisonCloseDraft={create,confirmClose,watch(dirty){handlers.add(dirty);return ()=>handlers.delete(dirty);}};
})();
