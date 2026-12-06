(() => {
 const api='https://intacxurcibujhozrxoq.supabase.co';
 const key='sb_publishable_UQW6bMoj2TKdphp7bU9ldw_QzULlU4D',sessionKey='budget-v2-session';
 const $=id=>document.getElementById(id),qs=new URLSearchParams(location.search),comparison=qs.get('comparison');
 const valid=id=>/^[1-9]\d{0,17}$/.test(String(id??''));
 const labelNumber=n=>'R#'+String(n).padStart(3,'0');
 let session;try{session=JSON.parse(sessionStorage.getItem(sessionKey)||'null');}catch{}
 let data=null,rows=[],editing=false,showOriginal=false,busy=false,baseline='',catalog={items:[],suppliers:[]};
 const copy=rows=>structuredClone(rows);
 const dirty=()=>!!data&&editing&&baseline!==JSON.stringify(rows);
 const controls=['edit','original','print','save','reissue','replacement','revision-history','reviewer','revision-note','send','cancel-send'];
 ComparisonCloseDraft.watch(dirty);
 function n(tag,text){const el=document.createElement(tag);if(text!=null)el.textContent=text;return el;}
 function label(text,control){const el=n('label',text);el.append(control);return el;}
 function button(text,fn,remove=false){const el=n('button',text);el.type='button';el.onclick=fn;if(remove)el.className='remove';return el;}
 const offerPrice=new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR'});
 function setBusy(value){
  busy=value;for(const id of controls)$(id).disabled=value;
  const fieldset=$('items-form');fieldset.inert=value;
  if(!value&&data)updateControls();
 }
 async function rpc(op,args={}){
  if(!session?.token)throw Error('Sign in from Workspace Home.');
  if(session.expires<Date.now()+30000){
   const response=await fetch(api+'/auth/v1/token?grant_type=refresh_token',{method:'POST',headers:{apikey:key,'Content-Type':'application/json'},body:JSON.stringify({refresh_token:session.refresh})});
   if(!response.ok)throw Error('Session expired. Sign in from Workspace Home.');
   const t=await response.json();session={token:t.access_token,refresh:t.refresh_token,expires:Date.now()+t.expires_in*1000};
   sessionStorage.setItem(sessionKey,JSON.stringify(session));
  }
  const response=await fetch(api+'/rest/v1/rpc/budget_v2_pricing_'+op,{method:'POST',headers:{apikey:key,Authorization:'Bearer '+session.token,'Content-Type':'application/json'},body:JSON.stringify(args)});
  const body=await response.json();if(!response.ok)throw Error(body?.message||'The revision could not be loaded.');return body;
 }
 function call(action,extra={}){
  return rpc('numbered_revision',{p_comparison_id:comparison,p_action:action,...extra});
 }
 function updateControls(){
  const draft=data.status==='draft',included=rows.filter(x=>x.included).length,omitted=rows.length-included;
  $('edit').hidden=!draft||editing||showOriginal;$('save').hidden=!draft||!editing;$('reissue').hidden=!draft||showOriginal;
  $('original').hidden=editing;$('print').hidden=editing;
  $('original').textContent=showOriginal?'Back to Revision':'View Original Returned Items';
  $('reissue').disabled=busy||included===0;
  $('replacement').hidden=!draft||!editing||omitted<1;
  $('omitted').textContent=showOriginal?'Original returned items as captured before revision.':omitted?omitted+(omitted===1?' removed line':' removed lines')+' not included in this revision. Unreplaced lines remain in Returned Items.':'';
 }
 function openData(result){
  data=result;rows=copy(data.rows);editing=false;showOriginal=false;baseline=JSON.stringify(rows);
  const title=data.comparison+' · '+labelNumber(data.number);
  $('revision-title').textContent=title;document.title=title;
  $('revision-status').textContent=data.status==='draft'?'Draft · Not sent':'Reissued · In the normal approval workflow';
  const select=$('revision-history');
  select.replaceChildren(...data.revisions.map(history=>new Option(labelNumber(history.number)+' · '+(history.status==='draft'?'Draft':'Reissued'),String(history.id),false,String(history.id)===String(data.id))));
  $('history-label').hidden=data.revisions.length<2;
  const url=new URL(location.href);url.searchParams.set('revision',data.id);history.replaceState(null,'',url);
  render();
 }
 function render(){
  const body=$('items');body.replaceChildren();
  for(const row of (showOriginal?data.original_rows:rows).filter(x=>x.included)){
   const tr=body.insertRow(),ident=tr.insertCell();
   ident.append(n('strong','Line '+row.line));
   if(row.return_note)ident.append(n('p',row.return_note));
   const item=tr.insertCell(),units=tr.insertCell(),quotes=tr.insertCell(),actions=tr.insertCell();
   actions.className='row-controls';
   if(!editing){
    item.append(n('strong',row.description||'—'),n('p',row.code||'—'));
    units.textContent=[row.quantity,row.unit].filter(v=>v!=null).join(' ');
    for(const o of row.offers){
     const text=[o.supplier,o.gross!==''&&o.gross!=null?offerPrice.format(Number(o.gross))+' gross':'No price',
      Number(o.discount)>0?o.discount+'% discount':null,o.alternative,o.note].filter(Boolean).join(' · ');
     quotes.append(n('p',text));
    }
    if(!row.offers.length)quotes.textContent='—';
    actions.textContent='—';continue;
   }
   const code=field(row,'code','Item Code','text',150),description=field(row,'description','Item Description','textarea',1000,true);
   code.control.setAttribute('list','revision-item-catalog');
   code.control.addEventListener('change',()=>{
    const match=(catalog.items||[]).find(x=>String(x.item_code).trim().toLowerCase()===String(row.code||'').trim().toLowerCase());
    if(match){row.code=match.item_code;row.description=match.description;row.unit=match.unit||row.unit;row.confirm_item_new=false;render();}
   });
   item.append(code.label,description.label,checkbox(row,'confirm_item_new','Confirm as New Catalog Item'));
   units.append(field(row,'quantity','Quantity','number',0,true,'0.001','0.001').label,field(row,'unit','Unit','text',50,true).label);
   for(const offer of row.offers)quotes.append(renderOffer(row,offer));
   quotes.append(button('Add Supplier Quote',()=>{row.offers.push({supplier:'',gross:'',discount:'0',alternative:'',note:''});render();}));
   actions.append(button('Remove Item',()=>{row.included=false;render();},true));
  }
  if(!body.rows.length){const td=body.insertRow().insertCell();td.colSpan=5;td.textContent='No items included. Add a replacement for a removed line before reissuing.';}
  updateControls();
 }
 function field(record,key,title,type,max,required=false,min,step){
  const el=n(type==='textarea'?'textarea':'input');
  if(type!=='textarea')el.type=type;if(max)el.maxLength=max;
  if(min!=null)el.min=min;if(step)el.step=step;
  el.value=record[key]??'';el.required=required;
  el.oninput=()=>{record[key]=el.value;updateControls();};
  return {control:el,label:label(title,el)};
 }
 function checkbox(record,key,title){
  const el=n('input');el.type='checkbox';el.checked=record[key]===true;el.onchange=()=>{record[key]=el.checked;};
  const holder=label(title,el);holder.className='confirm-catalog';return holder;
 }
 function renderOffer(row,offer){
  const group=n('div');group.className='quote';
  const grid=n('div');grid.className='quote-fields';
  const name=field(offer,'supplier','Supplier Name','text',300,true);name.control.setAttribute('list','revision-supplier-catalog');
  const variant=field(offer,'alternative','Alternative Specifications (optional)','text',400);
  variant.control.addEventListener('input',()=>{offer.alternative_key=null;});
  grid.append(name.label,checkbox(offer,'confirm_supplier_new','Confirm as New Supplier'),
   field(offer,'gross','Gross Unit Price (SAR)','number',0,true,'0','0.01').label,
   field(offer,'discount','Discount (%)','number',0,false,'0','0.01').label,
   variant.label,field(offer,'note','Price Note (optional)','text',600).label);
  group.append(grid,button('Remove Quote',()=>{row.offers=row.offers.filter(x=>x!==offer);render();},true));return group;
 }
 function lists(){
  const add=(id,options)=>{const list=n('datalist');list.id=id;list.append(...options);document.body.append(list);};
  add('revision-item-catalog',(catalog.items||[]).map(x=>new Option(x.description,x.item_code)));
  add('revision-supplier-catalog',(catalog.suppliers||[]).filter(x=>typeof x==='string').map(x=>new Option(x,x)));
 }
 async function persist(){
  await perform('save',{p_rows:rows});
  $('feedback').textContent='Draft saved. No items were sent.';
 }
 async function perform(op,extra){
  if(busy)throw Error('Wait for the current revision action to finish.');
  setBusy(true);
  try{
   const result=await call(op,{p_revision_id:data.id,p_version:data.version,...extra});
   openData(result);
  }finally{setBusy(false);}
 }
 async function leave(next){
  if(busy)return;
  if(dirty()){
   const choice=await ComparisonCloseDraft.confirmClose(persist);
   if(!choice)return;
   if(choice==='discard')editing=false;
  }
  next();
 }
 $('original').onclick=()=>{if(!busy&&!editing){showOriginal=!showOriginal;render();}};
 $('print').onclick=()=>{
  if(editing||!data)return;
  try{ProcurementReportPrint.print({title:showOriginal?'Original Returned Items':'Comparison Revision',meta:[$('revision-title').textContent,$('revision-status').textContent],
   sections:[{source:$('items-form'),omit:'tr > :last-child'}]});}
  catch(error){$('feedback').textContent=error.message;}
 };
 $('edit').onclick=()=>{if(busy)return;editing=true;$('feedback').textContent='';render();};
 $('save').onclick=()=>{persist().catch(error=>{$('feedback').textContent=error.message;});};
 $('replacement').onclick=()=>{
  const row=rows.find(x=>!x.included);if(!row||!editing)return;
  Object.assign(row,{included:true,code:'',description:'',quantity:'1',unit:'',offers:[],confirm_item_new:false});render();
  const rowElements=[...$('items').rows];rowElements[rows.filter(x=>x.included).indexOf(row)]?.querySelector('input')?.focus();
 };
 $('revision-history').onchange=()=>{
  const select=$('revision-history'),target=select.value;select.value=String(data.id);
  leave(()=>{const u=new URL(location.href);u.searchParams.set('revision',target);location.href=u;});
 };
 $('back').onclick=event=>{if(event.ctrlKey||event.metaKey||event.shiftKey||event.altKey)return;event.preventDefault();leave(()=>{location.href=$('back').href;});};
 $('items-form').onsubmit=event=>event.preventDefault();
 $('reissue').onclick=()=>{
  if(busy||!data)return;
  if(editing&&!$('items-form').reportValidity())return;
  const included=rows.filter(row=>row.included);
  if(!included.length||included.some(x=>!x.offers.length)){$('feedback').textContent='Every included item needs at least one supplier quote.';return;}
  $('send-summary').textContent=labelNumber(data.number)+' will send '+included.length+(included.length===1?' returned item':' returned items')+' to the first review stage.';
  $('first-stage').textContent=data.stage==='project'?'Project Manager Reviewer':'Purchasing Manager Reviewer';
  $('reviewer').replaceChildren(new Option('Select a reviewer',''),...data.recipients.map(x=>new Option(x.name,x.id)));
  $('send-feedback').textContent=data.recipients.length?'':'No eligible reviewer. Check the request or department assignment.';
  $('send').disabled=!data.recipients.length;$('revision-note').value='';
  $('reissue-dialog').showModal();
 };
 $('cancel-send').onclick=()=>{if(!busy)$('reissue-dialog').close();};
 $('reissue-dialog').addEventListener('cancel',event=>{if(busy)event.preventDefault();});
 $('reissue-form').onsubmit=async event=>{
  event.preventDefault();if(busy)return;$('send-feedback').textContent='Reissuing…';
  try{
   await perform('reissue',{p_rows:rows,p_recipient:$('reviewer').value,p_comment:$('revision-note').value.trim()});
   $('reissue-dialog').close();$('feedback').textContent='Revision reissued. Only its included returned items were sent.';
  }catch(error){$('send-feedback').textContent=error.message;}
 };
 async function init(){
  if(!valid(comparison))throw Error('Choose a comparison from Returned Items.');
  const requested=qs.get('revision');if(requested!==null&&!valid(requested))throw Error('This revision link is invalid.');
  const result=await call(requested?'read':'open',requested?{p_revision_id:requested}:{});
  openData(result);$('feedback').textContent='';
  catalog=await rpc('tender_catalog').catch(()=>({items:[],suppliers:[]}));lists();
 }
 init().catch(error=>{$('feedback').textContent=error.message;});
})();
