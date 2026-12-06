(() => {
 let catalogPromise;
 const nextName={project:'Project Manager Review',purchasing:'Purchasing Manager Review'};
 function make(tag,text){const el=document.createElement(tag);if(text!=null)el.textContent=text;return el;}
 function input(type,value='',max){
  const el=make('input');el.type=type;
  if(type==='checkbox')el.checked=!!value;
  else el.value=value??'';
  if(max)el.maxLength=max;
  return el;
 }
 function label(text,control){const el=make('label',text);el.append(control);return el;}
 function button(text,action){const el=make('button',text);el.type='button';el.onclick=action;return el;}
 function options(id,values){
  const list=make('datalist');list.id=id;
  for(const [value,text] of values)list.append(new Option(text,value));
  return list;
 }
 function mount({line,rpc,draft,onBusy,onSent}) {
  const host=make('div'),status=make('p');status.setAttribute('role','status');
  const edit=button('Edit Returned Item',async()=>{
   if(host.querySelector('form')||edit.disabled)return;
   edit.disabled=true;status.textContent='Loading the returned item…';
   try{
    const [details,catalog]=await Promise.all([
     rpc('returned_item_revision',{p_item_id:line.item_id,p_version:line.version,p_action:'load'}),
     (catalogPromise??=rpc('tender_catalog').catch(()=>{catalogPromise=null;return {items:[],suppliers:[]};}))
    ]);
    if(!host.isConnected)return;
    status.textContent='';edit.hidden=true;
    openEditor(details,catalog);
   }catch(error){status.textContent=error.message;}
   finally{edit.disabled=false;}
  });
  host.append(edit,status);
  function openEditor(details,catalog){
   const form=make('form'),offersField=make('fieldset'),offerRows=make('div');
   offersField.append(make('legend','Supplier Quotes'),offerRows);
   const key='returned-'+line.item_id+'-'+line.version;
   const items=new Map((catalog.items||[]).filter(x=>x.item_code).map(x=>[String(x.item_code),x]));
   const names=(catalog.suppliers||[]).filter(x=>typeof x==='string');
   const itemList=options(key+'-items',[...items].map(([code,x])=>[code,x.description]));
   const supplierList=options(key+'-suppliers',names.map(x=>[x,x]));
   const code=input('text',line.code,150);code.setAttribute('list',itemList.id);
   const description=make('textarea');description.value=line.description;description.required=true;description.maxLength=1000;
   const quantity=input('number',line.quantity);quantity.step='0.001';quantity.min='0.001';quantity.required=true;
   const unit=input('text',line.unit,50);unit.required=true;
   const newItem=input('checkbox');
   code.addEventListener('change',()=>{
    const item=items.get(code.value.trim());
    if(item){description.value=item.description;unit.value=item.unit||unit.value;newItem.checked=false;}
   });
   const comment=make('textarea');comment.rows=2;comment.maxLength=2000;comment.required=true;
   const recipient=make('select');recipient.required=true;recipient.add(new Option('Select a reviewer',''));
   for(const person of details.recipients||[])recipient.add(new Option(person.name,person.id));
   const submit=make('button','Resend Returned Item');submit.type='submit';submit.disabled=!details.recipients?.length;
   const sendTo=nextName[details.stage]||'Review';
   const rows=[];
   function addQuote(data={}){
    const group=make('fieldset');group.append(make('legend','Supplier Quote'));
    const supplier=input('text',data.supplier,300);supplier.required=true;supplier.setAttribute('list',supplierList.id);
    const gross=input('number',data.gross);gross.min='0';gross.step='0.01';gross.required=true;
    const discount=input('number',data.discount??0);discount.min='0';discount.max='100';discount.step='0.01';
    const alternative=input('text',data.alternative,400);
    const note=input('text',data.note,600),fresh=input('checkbox',data.confirm_supplier_new);
    const row={group,supplier,gross,discount,alternative,note,fresh,alternativeKey:data.alternative_key||null};
    group.append(label('Supplier Name',supplier),label('Confirm as a New Supplier',fresh),label('Gross Unit Price (SAR)',gross),
     label('Discount (%)',discount),label('Alternative Specifications (optional)',alternative),label('Price Note (optional)',note),
     button('Remove Quote',()=>{const i=rows.indexOf(row);if(i>=0)rows.splice(i,1);group.remove();sync();}));
    offerRows.append(group);rows.push(row);
   }
   function read(){
    return {code:code.value,description:description.value,quantity:quantity.value,unit:unit.value,comment:comment.value,
     confirm_item_new:newItem.checked,offers:rows.map(x=>({supplier:x.supplier.value,gross:x.gross.value,discount:x.discount.value||'0',
      alternative:x.alternative.value,alternative_key:x.alternativeKey,note:x.note.value,confirm_supplier_new:x.fresh.checked}))};
   }
   const proxy=make('textarea');proxy.hidden=true;
   function sync(){proxy.value=JSON.stringify(read());}
   function replaceOffers(values){
    offerRows.replaceChildren();rows.length=0;
    for(const quote of values)addQuote(quote);
   }
   replaceOffers(details.offers||[]);
   offersField.append(button('Add Supplier Quote',()=>{addQuote();sync();rows.at(-1).supplier.focus();}));
   proxy.addEventListener('input',()=>{
    try{
     const snapshot=JSON.parse(proxy.value);if(!Array.isArray(snapshot.offers))return;
     code.value=snapshot.code;description.value=snapshot.description;quantity.value=snapshot.quantity;unit.value=snapshot.unit;
     comment.value=snapshot.comment;newItem.checked=!!snapshot.confirm_item_new;replaceOffers(snapshot.offers);
    }catch{}
   });
   form.append(itemList,supplierList,make('p','Only this returned item and its quotes will change. Other items keep their current approvals.'),
    label('Item Code',code),label('Item Description',description),label('Quantity',quantity),label('Unit',unit),label('Confirm as a New Catalog Item',newItem),
    offersField,label('Revision Comment',comment),label('Restart at '+sendTo,recipient),submit);
   if(!details.recipients?.length)form.append(make('p','No eligible reviewer is available for '+sendTo+'. Check the request assignment or department permissions before resending.'));
   sync();
   const detach=draft?.bind(line.item_id+':'+line.version+':returned-edit',proxy);
   form.addEventListener('input',sync);
   form.addEventListener('change',sync);
   host.insertBefore(form,status);
   draft?.restore().catch(()=>{if(host.isConnected)status.textContent='Could not load your saved draft. Try reopening this comparison.';});
   let busy=false;
   form.addEventListener('submit',async event=>{
    event.preventDefault();if(busy||!recipient.value)return;
    const payload=read();
    if(!payload.offers.length){status.textContent='Add at least one valid supplier quote.';return;}
    busy=true;submit.disabled=true;onBusy(1);
    const controls=[...form.querySelectorAll('input,textarea,button,select')].filter(x=>!x.disabled);
    controls.forEach(x=>{x.disabled=true;});
    status.textContent='Resending this item…';
    try{
     const result=await rpc('returned_item_revision',{p_item_id:line.item_id,p_version:line.version,p_action:'resubmit',p_payload:payload,p_recipient:recipient.value});
     detach?.();form.remove();
     status.textContent='Item sent to '+(nextName[result.stage]||'review')+'. Other items were not changed.';
     await onSent();
    }catch(error){status.textContent=error.message;}
    finally{busy=false;onBusy(-1);submit.disabled=false;controls.forEach(x=>{x.disabled=false;});}
   });
  }
  return host;
 }
 globalThis.ReturnedItemEditor={mount};
})();
