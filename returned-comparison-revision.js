(() => {
 const api='https://intacxurcibujhozrxoq.supabase.co';
 const key='sb_publishable_UQW6bMoj2TKdphp7bU9ldw_QzULlU4D',sessionKey='budget-v2-session';
 const $=id=>document.getElementById(id),qs=new URLSearchParams(location.search),comparison=qs.get('comparison');
 const valid=id=>/^[1-9]\d{0,17}$/.test(String(id??''));
 const labelNumber=n=>'R#'+String(n).padStart(3,'0');
 let session;try{session=JSON.parse(sessionStorage.getItem(sessionKey)||'null');}catch{}
 let data=null,rows=[],editing=false,showOriginal=false,busy=false,baseline='',reportGeneration=0,timer=0,reportInfo={},commercialTerms={},catalog={items:[],suppliers:[]};
 const copy=rows=>structuredClone(rows);
 const snapshot=()=>JSON.stringify([rows,commercialTerms]);
 const dirty=()=>!!data&&editing&&baseline!==snapshot();
 const controls=['edit','original','print','export','save','report-view','reissue','replacement','revision-history','reviewer','revision-note','send','cancel-send'];
 ComparisonCloseDraft.watch(dirty);
 function n(tag,text){const el=document.createElement(tag);if(text!=null)el.textContent=text;return el;}
 function label(text,control){const el=n('label',text);el.append(control);return el;}
 function button(text,fn,remove=false){const el=n('button',text);el.type='button';el.onclick=fn;if(remove)el.className='remove';return el;}
 const reportDate=new Intl.DateTimeFormat('en-GB',{dateStyle:'medium',timeZone:'Asia/Riyadh'});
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
  const response=await fetch(api+'/rest/v1/rpc/budget_v2_'+(op==='workspace_access'?'access':'pricing_'+op),{method:'POST',headers:{apikey:key,Authorization:'Bearer '+session.token,'Content-Type':'application/json'},body:JSON.stringify(args)});
  const body=await response.json();if(!response.ok)throw Object.assign(Error(body?.message||'The revision could not be loaded.'),{code:body?.code});return body;
 }
 async function call(action,extra={}){
  const args={p_comparison_id:comparison,p_action:action,...extra};
  try{return await rpc('numbered_revision_with_terms',args);}
  catch(error){if(error.code!=='PGRST202'||Object.hasOwn(extra,'p_supplier_terms'))throw error;return rpc('numbered_revision',args);}
 }
 function updateControls(){
  const draft=data.status==='draft'&&data.can_edit!==false,included=rows.filter(x=>x.included).length,omitted=rows.length-included;
  $('edit').hidden=!draft||editing||showOriginal;$('save').hidden=!draft||!editing;$('reissue').hidden=!draft||showOriginal;
  $('original').hidden=editing;$('print').hidden=editing;$('export').hidden=editing;$('report-view').hidden=!editing;
  $('original').textContent=showOriginal?'Back to Revision':'View Original Returned Items';
  $('reissue').disabled=busy||included===0;
  $('replacement').hidden=!draft||!editing||omitted<1;
  $('omitted').textContent=showOriginal?'Original returned items as captured before revision.':omitted?omitted+(omitted===1?' removed line':' removed lines')+' not included in this revision. Unreplaced lines remain in All Comparisons.':'';
 }
 function openData(result){
  data=result;rows=copy(data.rows);commercialTerms=Object.fromEntries((result.supplier_terms||[]).map(term=>[supplierKey(term),term]));editing=false;showOriginal=false;baseline=snapshot();
  if(data.coverage){
   reportInfo={title:data.coverage.title,date:data.coverage.date,creator:data.coverage.assignee};
   $('back').href='./supplier-workflow.html';
  }
  const title=data.comparison+' · '+labelNumber(data.number);
  $('revision-title').textContent=reportInfo.title||title;document.title=title;
  $('revision-status').textContent=(data.status==='draft'?'Draft · Not sent':'Reissued · In the normal approval workflow')+
   (data.coverage?' · On behalf of '+data.coverage.assignee:'');
  const select=$('revision-history');
  select.replaceChildren(...data.revisions.map(history=>new Option(labelNumber(history.number)+' · '+(history.status==='draft'?'Draft':'Reissued'),String(history.id),false,String(history.id)===String(data.id))));
  $('history-label').hidden=data.revisions.length<2;
  const url=new URL(location.href);url.searchParams.set('revision',data.id);history.replaceState(null,'',url);
  render();
 }
 function scaled(value,precision,wholeDigits){
  const raw=String(value??'').trim(),match=raw.match(new RegExp('^(\\d{1,'+wholeDigits+'})(?:\\.(\\d{1,'+precision+'}))?$'));
  if(!match)return null;
  return BigInt(match[1]+(match[2]||'').padEnd(precision,'0'));
 }
 function netCents(offer){
  const gross=scaled(offer.gross,2,13),discount=scaled(offer.discount===''||offer.discount==null?'0':offer.discount,2,3);
  return gross!==null&&discount!==null&&discount<=10000n?(gross*(10000n-discount)+5000n)/10000n:null;
 }
 const supplierKey=offer=>String(offer.supplier??'').trim().toLowerCase();
 const variantKey=offer=>String(offer.alternative??'').trim()?offer.alternative_key||'specification:'+String(offer.alternative).trim():'';
 function reportModel(source){
  const suppliers=new Map();
  const items=source.map(row=>{
   const quantity=scaled(row.quantity,3,12);
   const offers=row.offers.flatMap((offer,index)=>{
    const supplier=String(offer.supplier??'').trim();
    if(!supplier)return [];
    const key=supplier.toLowerCase();
    if(!suppliers.has(key))suppliers.set(key,{id:suppliers.size+1,name:supplier});
    const net=netCents(offer);
    const total=net!==null&&quantity!==null?(net*quantity+500n)/1000n:null;
    const alternative=String(offer.alternative??'').trim();
    return [{id:'quote-'+row.item_id+'-'+index,supplier_id:suppliers.get(key).id,net_unit_price_sar:net===null?null:Number(net)/100,
     line_total_sar:total===null?null:Number(total)/100,alternative_description:alternative||null,
     alternative_key:alternative?(offer.alternative_key||'specification:'+alternative):null,price_note:offer.note||null}];
   });
   return {id:row.item_id,line_no:row.line,item_code:row.code,description:row.description||'Unnamed returned item',quantity:row.quantity,unit:row.unit,offers};
  });
  const status=showOriginal?'Original Returned Items':data.status==='draft'?'Revision Draft · Not sent':'Revision Reissued';
  const stamped=new Date(data.reissued_at||'');
  for(const supplier of suppliers.values()){
   const termKey=supplier.name.toLowerCase();
   const terms=!showOriginal&&Object.hasOwn(commercialTerms,termKey)?commercialTerms[termKey]:null;
   if(terms){for(const key of ['payment_terms','supply_terms','delivery_notes','quote_discount_sar','quote_discount_mode'])supplier[key]=terms[key];}
   else supplier.payment_terms=reportInfo.terms?.get(supplier.name.toLowerCase())||null;
  }
  return {comparison_no:data.comparison+' · '+labelNumber(data.number),comparison_date:reportInfo.date||(Number.isFinite(stamped.valueOf())?reportDate.format(stamped):''),
   created_by_name:reportInfo.creator,status,suppliers:[...suppliers.values()],items};
 }
 function renderReport(){
  const host=$('report-content'),generation=++reportGeneration;
  const shown=(showOriginal?data.original_rows:rows).filter(x=>x.included);
  const raw=reportModel(shown),renderer=globalThis.SupplierComparisonReport;
  const report=!showOriginal&&Array.isArray(data.supplier_terms)?renderer.applyQuoteDiscounts(raw):raw;
  const markup=renderer.markup(report,{showTerms:(!!reportInfo.terms?.size||!!data.supplier_terms?.length)&&!editing});
  host.innerHTML=markup;
  if(!showOriginal&&!editing&&data.supplier_terms?.some(term=>Number(term.quote_discount_sar)>0))
   host.querySelector('.report-head')?.after(n('p','Quote discounts shown here are conditional on the supplier terms. The issuance workflow determines the final discount.'));
  if(editing){
   const pivot=host.querySelector('#report-pivot-title');
   // Replace only the report's comparison matrix with its editable counterpart.
   // Summary cards, chart and context stay in the same report.
   const next=pivot.nextElementSibling;
   if(next?.classList.contains('panel-copy'))next.remove();
   if(pivot.nextElementSibling?.querySelector('.report-pivot'))pivot.nextElementSibling.remove();
   pivot.after($('items-form'));
   pivot.textContent='Edit Returned Items';
  }
  renderer.hydratePriceNotes?.(host);
  const meta=host.querySelector('.report-meta');
  for(const [label,value] of reportInfo.context||[])if(value)meta?.append(n('br'),label+' · '+value);
  const returns=shown.filter(x=>String(x.return_note??'').trim());
  if(returns.length){
   const heading=n('h3','Return Reasons');heading.className='report-section-title';
   const list=n('ol');for(const row of returns)list.append(n('li','Line '+row.line+' · '+row.return_note));
   host.append(heading,list);
  }
  if(!editing&&report.items.length)renderer.renderHistoricalPriceMovement(report.items,()=>renderer.loadComparisonHistoricalPrices(report.items,rpc),{suppliers:report.suppliers})
   .then(result=>{
    if(generation!==reportGeneration||editing)return;
    host.insertAdjacentHTML('beforeend',result.markup);
   }).catch(()=>{});
 }
 function scheduleMetrics(){
  updateControls();
  clearTimeout(timer);
  if(!editing)return;
  timer=setTimeout(()=>{
   if(!editing)return;
   const host=$('report-content'),renderer=globalThis.SupplierComparisonReport;
   const fresh=n('div');
   fresh.innerHTML=renderer.markup(reportModel(rows.filter(x=>x.included)),{showTerms:false});
   const current=host.querySelector('.report-summary'),updated=fresh.querySelector('.report-summary');
   if(current&&updated)current.replaceWith(updated);
   const chart=host.querySelector('.report-chart-container'),pivot=host.querySelector('#report-pivot-title');
   const source=fresh.querySelector('.comparison-chart')||fresh.querySelector('.report-summary')?.nextElementSibling?.nextElementSibling;
   if(chart&&source)chart.replaceChildren(source);
   for(const net of $('items-form').querySelectorAll('[data-edit-net]'))net.refreshMoney?.();
  },140);
 }
 function keepChartContainer(){
  const host=$('report-content'),summary=host.querySelector('.report-summary'),chart=summary?.nextElementSibling?.nextElementSibling;
  if(chart&&chart.id!=='report-pivot-title'){
   const section=n('div');section.className='report-chart-container';chart.before(section);section.append(chart);
  }
 }
 function render(){
  clearTimeout(timer);
  const form=$('items-form'),host=$('report-content'),body=$('items'),head=$('items-head');
  if(form.parentNode===host)host.after(form);
  host.hidden=false;form.hidden=!editing;
  renderReport();
  if(!editing){updateControls();return;}
  keepChartContainer();
  body.replaceChildren();head.replaceChildren();
  const active=rows.filter(row=>row.included),suppliers=new Map();
  for(const row of active)for(const quote of row.offers){
   const key=supplierKey(quote);if(!suppliers.has(key))suppliers.set(key,String(quote.supplier??'').trim()||'New Supplier Quote');
  }
  renderCommercialTerms(suppliers);
  const headers=head.insertRow();
  for(const title of ['Item','Quantity / Unit',...suppliers.values(),'Actions']){
   const cell=n('th',title);cell.scope='col';headers.append(cell);
  }
  for(let index=2;index<headers.cells.length-1;index++)headers.cells[index].className='edit-supplier';
  for(const row of active){
   const tr=body.insertRow();tr.dataset.reportItem=row.item_id;
   const item=n('th');item.className='edit-item';item.scope='row';tr.append(item);
   const units=tr.insertCell();units.className='edit-qty';
   item.append(n('strong','Line '+row.line));
   if(row.return_note){const note=n('small',row.return_note);note.className='edit-return-note';item.append(note);}
   const code=field(row,'code','Item Code','text',150),description=field(row,'description','Item Description','textarea',1000,true);
   const unit=field(row,'unit','Unit','text',50,true);
   code.control.setAttribute('list','revision-item-catalog');
   const confirmed=checkbox(row,'confirm_item_new','Confirm as New Catalog Item');
   code.control.addEventListener('change',()=>{
    const match=(catalog.items||[]).find(x=>String(x.item_code).trim().toLowerCase()===String(row.code||'').trim().toLowerCase());
    if(match){
     row.code=code.control.value=match.item_code;row.description=description.control.value=match.description;
     row.unit=unit.control.value=match.unit||row.unit;row.confirm_item_new=false;confirmed.querySelector('input').checked=false;scheduleMetrics();
    }
   });
   item.append(code.label,description.label,confirmed);
   units.append(field(row,'quantity','Quantity','number',0,true,'0.001','0.001').label,unit.label);
   appendQuotes(tr,row,suppliers,'');
   const actions=tr.insertCell();actions.className='row-controls';
   actions.append(button('Add Supplier Quote',()=>{row.offers.push({supplier:'',gross:'',discount:'0',alternative:'',note:''});render();}),button('Remove Item',()=>{row.included=false;render();},true));
   const variants=new Map();
   for(const quote of row.offers)if(variantKey(quote))variants.set(variantKey(quote),quote.alternative);
   for(const [key,name] of variants){
    const alt=body.insertRow();alt.className='edit-alternative';
    const altName=n('th','Alternative · '+name);altName.scope='row';alt.append(altName);
    alt.insertCell().textContent='Same item quantity';
    appendQuotes(alt,row,suppliers,key);alt.insertCell().textContent='—';
   }
  }
  if(!body.rows.length){const td=body.insertRow().insertCell();td.colSpan=3+suppliers.size;td.textContent='No items included. Add a replacement for a removed line before reissuing.';}
  updateControls();
 }
 function appendQuotes(tr,row,suppliers,variant){
  for(const key of suppliers.keys()){
   const cell=tr.insertCell();cell.className='edit-supplier';
   const found=row.offers.filter(offer=>supplierKey(offer)===key&&variantKey(offer)===variant);
   for(const offer of found)cell.append(renderOffer(row,offer));
   if(!found.length)cell.textContent='—';
  }
 }
 function field(record,key,title,type,max,required=false,min,step){
  const el=n(type==='textarea'?'textarea':'input');
  if(type!=='textarea')el.type=type;if(max)el.maxLength=max;
  if(min!=null)el.min=min;if(step)el.step=step;
  el.value=record[key]??'';el.required=required;
  el.oninput=()=>{record[key]=el.value;scheduleMetrics();};
  return {control:el,label:label(title,el)};
 }
 function checkbox(record,key,title){
  const el=n('input');el.type='checkbox';el.checked=record[key]===true;el.onchange=()=>{record[key]=el.checked;};
  const holder=label(title,el);holder.className='confirm-catalog';return holder;
 }
 function renderOffer(row,offer){
  const group=n('div');group.className='inline-quote';
  const name=field(offer,'supplier','Supplier Name','text',300,true);name.control.setAttribute('list','revision-supplier-catalog');
  const price=field(offer,'gross','Gross Unit Price (SAR)','number',0,true,'0','0.01');
  const net=n('small');net.dataset.editNet='';net.className='edit-money';
  net.refreshMoney=()=>{
   const cents=netCents(offer),qty=scaled(row.quantity,3,12);
   const amount=cents!==null&&qty!==null?(cents*qty+500n)/1000n:null;
   const fmt=SupplierComparisonReport.fmtReportMoney;
   net.textContent='Net '+fmt(cents===null?null:Number(cents)/100)+' · Total '+fmt(amount===null?null:Number(amount)/100);
  };net.refreshMoney();
  const more=n('details');more.append(n('summary','Quote details'));
  const variant=field(offer,'alternative','Alternative Specifications (optional)','text',400);
  variant.control.addEventListener('input',()=>{offer.alternative_key=null;});
  const discount=field(offer,'discount','Discount (%)','number',0,false,'0','0.01');discount.control.max='100';
  more.append(checkbox(offer,'confirm_supplier_new','Confirm as New Supplier'),discount.label,variant.label,
   field(offer,'note','Price Note (optional)','text',600).label,
   button('Remove Quote',()=>{row.offers=row.offers.filter(x=>x!==offer);render();},true));
  group.append(name.label,price.label,net,more);return group;
 }
 function lists(){
  const add=(id,options)=>{const list=n('datalist');list.id=id;list.append(...options);document.body.append(list);};
  add('revision-item-catalog',(catalog.items||[]).map(x=>new Option(x.description,x.item_code)));
  add('revision-supplier-catalog',(catalog.suppliers||[]).filter(x=>typeof x==='string').map(x=>new Option(x,x)));
 }
 function renderCommercialTerms(suppliers){
  const section=$('revision-commercial-terms'),target=$('revision-commercial-fields');
  section.hidden=!Array.isArray(data.supplier_terms);
  target.replaceChildren();
  if(section.hidden)return;
  for(const [key,name] of suppliers){
   if(!key)continue;
   const entry=Object.hasOwn(commercialTerms,key)?commercialTerms[key]:{supplier:name,payment_terms:'',supply_terms:'',delivery_notes:'',quote_discount_sar:0,quote_discount_mode:'full_quote_only'};
   const pair=(k,title,type,max)=>{const input=n(type==='textarea'?'textarea':'input');if(type!=='textarea')input.type=type;
    input.value=entry[k]??'';if(type==='number'){input.min='0';input.step='0.01';input.max='9999999999999.99';}else input.maxLength=max;
    input.oninput=()=>{entry[k]=input.value;Object.defineProperty(commercialTerms,key,{value:entry,writable:true,enumerable:true,configurable:true});};return label(title,input);};
   const mode=n('select');mode.append(new Option('Full quote only','full_quote_only'),new Option('Proportional','proportional'));
   mode.value=entry.quote_discount_mode;
   mode.onchange=()=>{entry.quote_discount_mode=mode.value;Object.defineProperty(commercialTerms,key,{value:entry,writable:true,enumerable:true,configurable:true});};
   const box=n('fieldset');box.append(n('legend',name),pair('payment_terms','Payment Terms','text',1000),
    pair('supply_terms','Delivery Terms','text',1000),pair('delivery_notes','Delivery Notes','textarea',2000),
    pair('quote_discount_sar','Additional Quote Discount (SAR)','number'),label('Quote Discount Condition',mode));
   target.append(box);
  }
 }
 function commercialPayload(){
  if(!Array.isArray(data.supplier_terms))return {};
  const names=new Set(rows.filter(row=>row.included).flatMap(row=>row.offers.map(supplierKey)));
  return {p_supplier_terms:Object.entries(commercialTerms).filter(([key])=>names.has(key)).map(([,entry])=>entry)};
 }
 async function persist(){
  await perform('save',{p_rows:rows,...commercialPayload()});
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
  try{
   const report=$('report-content');
   report.querySelector('.report-chart-wrap')?.previousElementSibling?.setAttribute('data-print-omit','');
   ProcurementReportPrint.print({title:showOriginal?'Original Returned Items':'Comparison Report',
    meta:[data.comparison+' · '+labelNumber(data.number),$('revision-title').textContent,$('revision-status').textContent],
    sections:[{source:report,omit:'.comparison-chart,.report-chart-wrap,[data-print-omit]'}]});
  }
  catch(error){$('feedback').textContent=error.message;}
 };
 $('export').onclick=async()=>{
  if(editing||busy||!data)return;
  if(!globalThis.ExcelJS){$('feedback').textContent='Excel export could not be loaded. Refresh to try again.';return;}
  $('export').disabled=true;
  try{
   const report=reportModel((showOriginal?data.original_rows:rows).filter(row=>row.included));
   const wb=new ExcelJS.Workbook(),sheet=wb.addWorksheet('Comparison');
   sheet.addRow(['Comparison',report.comparison_no,'Status',report.status]);
   sheet.addRow(['Pricing Date',report.comparison_date,'Prepared by',report.created_by_name||'']);
   for(const [label,value] of reportInfo.context||[])if(value)sheet.addRow([label,value]);
   sheet.addRow([]);
   const header=sheet.addRow(['Line','Item Code','Item','Quantity','Unit',...report.suppliers.flatMap(s=>[s.name+' Net Unit Price (SAR)',s.name+' Line Total (SAR)']),'Lowest Supplier']);
   header.font={bold:true};
   for(const item of report.items){
    const prices=report.suppliers.flatMap(s=>{
     const quote=item.offers.find(o=>o.supplier_id===s.id&&!o.alternative_description);
     return [quote?.net_unit_price_sar??null,quote?.line_total_sar??null];
    });
    const best=SupplierComparisonReport.rankedReportOffers(item)[0];
    sheet.addRow([item.line_no,item.item_code,item.description,item.quantity,item.unit,...prices,report.suppliers.find(s=>s.id===best?.supplier_id)?.name||'']);
   }
   sheet.columns.forEach((col,i)=>{col.width=i===2?38:i>=5?24:18;});
   const alternates=report.items.flatMap(item=>item.offers.filter(o=>o.alternative_description).map(offer=>[item.line_no,item.item_code,item.description,offer.alternative_description,
    report.suppliers.find(s=>s.id===offer.supplier_id)?.name,offer.net_unit_price_sar,offer.line_total_sar,offer.price_note]));
   if(alternates.length){
    const alt=wb.addWorksheet('Alternatives');
    alt.addRow(['Line','Item Code','Item','Alternative','Supplier','Net Unit Price (SAR)','Line Total (SAR)','Note']).font={bold:true};
    for(const row of alternates)alt.addRow(row);
    alt.columns.forEach(col=>{col.width=24;});
   }
   const file=await wb.xlsx.writeBuffer(),href=URL.createObjectURL(new Blob([file],{type:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'}));
   const link=n('a');link.href=href;link.download=(data.comparison+'-'+labelNumber(data.number)+(showOriginal?'-original':'')).replace(/[^A-Za-z0-9._-]/g,'-')+'.xlsx';
   document.body.append(link);link.click();link.remove();setTimeout(()=>URL.revokeObjectURL(href),1000);
  }catch(error){$('feedback').textContent=error.message;}
  finally{$('export').disabled=busy;}
 };
 async function loadReportHeader(){
  const optional=(name,args)=>rpc(name,args).catch(()=>null);
  const args={p_comparison_id:comparison};
  const [comparisonInfo,details,master]=await Promise.all([optional('get_report',args),optional('report_details',args),optional('master_data')]);
  const lookup=(list,id,field='name')=>list?.find(row=>String(row.id)===String(id))?.[field];
  const built={
   title:comparisonInfo?.title,date:comparisonInfo?.comparison_date,creator:comparisonInfo?.created_by_name,
   terms:new Map((details?.suppliers||[]).filter(x=>x.name&&x.payment_terms).map(x=>[x.name.toLowerCase(),x.payment_terms])),
   context:[['Project',lookup(master?.projects,details?.project_id)],['Customer',lookup(master?.customers,details?.customer_id)],
    ['Department',lookup(master?.departments,details?.department_id)],['Client Purchase Request',lookup(master?.orders,details?.order_id,'order_number')||lookup(master?.orders,details?.order_id,'code')]]
  };
  reportInfo=built;
  if(built.title)$('revision-title').textContent=built.title;
  if(!editing)render();
 }
 $('regroup').onclick=()=>{if(editing&&!busy)render();};
 $('report-view').onclick=()=>void leave(()=>{editing=false;rows=copy(data.rows);commercialTerms=Object.fromEntries((data.supplier_terms||[]).map(term=>[supplierKey(term),term]));baseline=snapshot();render();});
 function openOriginalTender(){
  if(!busy&&data?.status==='draft')location.href='./supplier-pricing.html?view=comparisons&revise='+encodeURIComponent(comparison);
 }
 $('edit').onclick=()=>{
  if(!data?.coverage){openOriginalTender();return;}
  if(busy||data.status!=='draft'||data.can_edit===false)return;
  editing=true;showOriginal=false;baseline=snapshot();render();
 };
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
  if(!data?.coverage){openOriginalTender();return;}
  if(busy||data.status!=='draft'||data.can_edit===false||!rows.some(row=>row.included))return;
  if(editing&&!$('items-form').reportValidity())return;
  const candidates=data.recipients||[];
  $('reviewer').replaceChildren(new Option('Select a reviewer',''),...candidates.map(x=>new Option(x.name,x.id)));
  if(candidates.length===1)$('reviewer').value=String(candidates[0].id);
  const showReviewer=()=>{$('reissue-selected-reviewer').textContent=$('reviewer').value?'Selected reviewer: '+$('reviewer').selectedOptions[0].textContent:'';};
  $('reviewer').onchange=showReviewer;showReviewer();
  $('first-stage').textContent=data.stage==='project'?'Project Manager':'Purchasing Manager';
  $('revision-note').value='';
  $('send-summary').textContent='Only included returned items will be reissued under your own account.';
  $('send-feedback').textContent=candidates.length?'':'No eligible reviewer. Check the current request assignment.';
  $('send').disabled=!candidates.length;
  $('reissue-dialog').showModal();
 };
 $('cancel-send').onclick=()=>{if(!busy)$('reissue-dialog').close();};
 $('reissue-dialog').addEventListener('cancel',event=>{if(busy)event.preventDefault();});
 $('reissue-form').onsubmit=async event=>{
  event.preventDefault();if(busy)return;$('send-feedback').textContent='Reissuing…';
  try{
   await perform('reissue',{p_rows:rows,...commercialPayload(),p_recipient:$('reviewer').value,p_comment:$('revision-note').value.trim()});
   $('reissue-dialog').close();$('feedback').textContent='Revision reissued. Only its included returned items were sent.';
  }catch(error){$('send-feedback').textContent=error.message;}
 };
 async function init(){
  if((await rpc('workspace_access'))?.system_admin===true){location.replace('./?view=system-administration');return;}
  if(!valid(comparison))throw Error('Choose a comparison from All Comparisons.');
  const requested=qs.get('revision');if(requested!==null&&!valid(requested))throw Error('This revision link is invalid.');
  const result=await call(requested?'read':'open',requested?{p_revision_id:requested}:{});
  openData(result);$('feedback').textContent='';
  if(qs.get('edit')==='1'&&!result.coverage){
   const url=new URL(location.href);url.searchParams.delete('edit');history.replaceState(null,'',url);
   if(data.status==='draft'){openOriginalTender();return;}
  }
  if(!result.coverage)void loadReportHeader().catch(()=>{});
  catalog=await rpc('tender_catalog').catch(()=>({items:[],suppliers:[]}));lists();
 }
 init().catch(error=>{$('feedback').textContent=error.message;});
})();
