(() => {
'use strict';
const api='https://intacxurcibujhozrxoq.supabase.co',key='sb_publishable_UQW6bMoj2TKdphp7bU9ldw_QzULlU4D',sessionKey='budget-v2-session';
const q=id=>document.getElementById(id);
const node=(tag,text,cls)=>{const e=document.createElement(tag);if(text!=null)e.textContent=text;if(cls)e.className=cls;return e;};
const sar=new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR',minimumFractionDigits:2});
const today=()=>new Intl.DateTimeFormat('sv-SE',{timeZone:'Asia/Riyadh'}).format(new Date());
const money=num=>num==null?'—':sar.format(num);
const totals=rows=>rows.reduce((n,r)=>n+Math.round(Number(r.amount)*100),0)/100;
const kinds={budget:'Budget',forecast:'Remaining Forecast'};
const contracts={build_operate:'Build & Operate / Monthly Rental',industrial:'Industrial Construction & Fabrication',supply:'Supply & Trading',services:'Technical Services'};
const classes={fixed:'Fixed OPEX',variable:'Variable OPEX',mixed:'Mixed OPEX',capital:'Capital Investment'};
const buckets={open_commitment:'Open Commitment Balance',uncommitted:'Uncommitted Remaining Cost'};
const ledgerKinds={cost:'Actual Cost',planned_billing:'Planned Billing',invoice:'Issued Invoice',receipt:'Receipt Allocated to Invoice',payment:'Payment'};
const stages={draft:'Draft',project_review:'Project Manager Review',finance_review:'Finance Review',approved:'Approved'};
let data=null,catalog=[],demo=false,demoRole='creator',ticket=0,draft=null,busy=false,view='overview',refreshing=null;
const notice=(message,error=false)=>{q('notice').textContent=message;q('notice').className=error?'error':'';};
const formatMonth=month=>month?month.slice(0,7):'—';
const getSession=()=>{try{return JSON.parse(sessionStorage.getItem(sessionKey));}catch{return null;}};
async function token(){
 const current=getSession();
 if(!current?.token)throw Error('Sign in from Workspace Home to open shared Client Purchase Requests.');
 if(current.expires>Date.now()+30000)return current.token;
 if(!current.refresh)throw Error('Your session has expired. Sign in again from Workspace Home.');
 if(!refreshing)refreshing=(async()=>{
  const r=await fetch(api+'/auth/v1/token?grant_type=refresh_token',{method:'POST',headers:{apikey:key,'Content-Type':'application/json'},body:JSON.stringify({refresh_token:current.refresh})});
  if(!r.ok)throw Error('Your session has expired. Sign in again from Workspace Home.');
  const x=await r.json();
  const next={token:x.access_token,refresh:x.refresh_token,expires:Date.now()+x.expires_in*1000};
  sessionStorage.setItem(sessionKey,JSON.stringify(next));return next.token;
 })().finally(()=>{refreshing=null;});
 return refreshing;
}
async function rpc(name,payload={}){
 const response=await fetch(api+'/rest/v1/rpc/budget_gate_'+name,{method:'POST',headers:{apikey:key,Authorization:'Bearer '+await token(),'Content-Type':'application/json'},body:JSON.stringify(payload)});
 const value=await response.json().catch(()=>null);
 if(!response.ok)throw Error(value?.message||'Could not load the Budget Control Gate.');
 return value;
}
function table(headers,rows){
 const wrap=node('div',null,'gate-scroll'),t=node('table'),h=t.createTHead().insertRow(),body=t.createTBody();
 for(const label of headers){const th=node('th',label);th.scope='col';h.append(th);}
 for(const cols of rows){const row=body.insertRow();for(const col of cols){const td=row.insertCell();if(col instanceof Node)td.append(col);else td.textContent=col??'—';}}
 wrap.append(t);return wrap;
}
function pick(options,value){
 const select=node('select');
 for(const [val,label] of Object.entries(options))select.add(new Option(label,val));
 select.value=value??Object.keys(options)[0]??'';return select;
}
function button(label,handler,cls){
 const b=node('button',label,cls);b.type='button';b.onclick=handler;return b;
}
function label(title,field){const el=node('label',title);el.append(field);return el;}
const nameDept=id=>data?.departments.find(d=>String(d.id)===String(id))?.name||'—';
const approved=(kind,earliest=false)=>data.plans.filter(p=>p.kind===kind&&p.status==='approved').sort((a,b)=>earliest?a.revision-b.revision:b.revision-a.revision)[0];
const latestApprovedLines=()=>approved('budget')?.lines||[];
const allMonths=()=>[...new Set([...latestApprovedLines(),...data.actual,...(approved('forecast')?.lines||[])].map(x=>x.month))].sort();
function dashboard(){
 const orig=approved('budget',true),budget=approved('budget'),forecast=approved('forecast'),lines=budget?.lines||[];
 const actual=totals(data.actual),capital=totals(lines.filter(x=>x.cost_class==='capital'));
 const commitment=forecast?totals(forecast.lines.filter(l=>l.bucket==='open_commitment')):null;
 const remaining=forecast?totals(forecast.lines.filter(l=>l.bucket==='uncommitted')):null;
 const eac=forecast&&data.actual_at_forecast!=null&&!data.actual_unmapped_count?Number(data.actual_at_forecast)+commitment+remaining:null;
 const change=eac!=null&&budget?eac-totals(lines):null;
 const metrics=[['Original approved budget',orig?totals(orig.lines):null],['Current approved budget',budget?totals(lines):null],
  ['Capital within approved budget',budget?capital:null],['Actual recorded costs',data.actual.length?actual:null],
  ['Open commitments · forecast input',commitment],['Uncommitted remaining forecast',remaining],['EAC at cut-off',eac],['Budget overrun / (underrun)',change]];
 q('metrics').replaceChildren(...metrics.map(([title,amount])=>{const card=node('article');card.append(node('small',title),node('strong',money(amount)));return card;}));
 const notes=[];
 if(forecast)notes.push('Forecast cut-off: '+data.forecast_cutoff+'. EAC uses recorded costs through that date and approved remaining forecast inputs. The Supplier Pricing awards are not added.');
 else notes.push('EAC is available after an approved Remaining Forecast. Missing forecast is not treated as zero.');
 if(data.actual_unmapped_count)notes.push(data.actual_unmapped_count+' cost row(s) cannot be matched to a request department. EAC is suppressed until resolved.');
 notes.push('Combined cost-control envelope, not accounting profit. Capital remains separately reported.');
 q('metric-note').textContent=notes.join(' ');
 const monthly=allMonths().map(month=>({month,budget:totals(lines.filter(l=>l.month===month)),actual:totals(data.actual.filter(l=>l.month===month))}));
 drawChart(monthly);
 const departmentRows=data.departments.map(d=>{
  const dept=lines.filter(l=>String(l.department_id)===String(d.id));
  const cost=data.actual.filter(l=>String(l.department_id)===String(d.id));
  return [d.name,...Object.keys(classes).map(c=>money(budget?totals(dept.filter(l=>l.cost_class===c)):null)),money(cost.length?totals(cost):null)];
 });
 const dHead=['Department',...Object.values(classes).map(x=>'Budget · '+x),'Actual Total'];
 q('departments').replaceChildren(table(dHead,departmentRows));
 const actualByClass=Object.keys(classes).map(k=>[classes[k],money(data.actual.length?totals(data.actual.filter(x=>x.cost_class===k)):null)]);
 q('departments').append(node('h3','Actual costs by classification'),table(['Cost Class','Actual (SAR)'],actualByClass));
 const report=q('report-data');report.replaceChildren(node('p',data.request.reference+' · '+data.request.project+(demo?' · Synthetic demo':'')),
  table(['Metric','SAR'],metrics.map(([title,value])=>[title,money(value)])),node('p',notes.join(' '),'quiet'),
  node('h3','Department control'),table(dHead,departmentRows),node('h3','Actual costs by classification'),table(['Cost Class','Actual (SAR)'],actualByClass),node('h3','Monthly cost comparison'),
  table(['Month','Approved Budget','Actual'],monthly.map(r=>[formatMonth(r.month),budget?money(r.budget):'—',money(r.actual)])),
  node('h3','Billing and cash movements'),table(['Month','Planned Billing','Issued Invoices','Collected','Paid','Net Cash Movement'],
   data.cash.map(r=>[formatMonth(r.month),money(r.planned),money(r.billed),money(r.collected),money(r.paid),money(r.collected-r.paid)])));
 q('export').onclick=()=>csv(data.request.reference,metrics,departmentRows,monthly);
}
function drawChart(rows){
 const host=q('chart');host.replaceChildren();
 if(!rows.length){host.append(node('p','No approved budget or recorded costs yet.','quiet'));return;}
 const canvas=node('div',null,'chart-block'),legend=node('p',null,'legend');
 for(const [cls,text] of [['budget','Approved budget'],['actual','Actual recorded cost']]){
  const span=node('span');span.append(node('i',null,'bar '+cls),document.createTextNode(text));legend.append(span);
 }
 canvas.append(legend);
 const scale=Math.max(1,...rows.flatMap(x=>[Math.abs(x.budget),Math.abs(x.actual)]));
 for(const {month,budget,actual} of rows){
  const row=node('div',null,'chart-row'),track=node('div',null,'bar-track');
  row.append(node('span',formatMonth(month)),track);
  row.setAttribute('aria-label',formatMonth(month)+' Budget '+money(budget)+' Actual '+money(actual));
  for(const [cls,amount] of [['budget',budget],['actual',actual]]){
   const bar=node('div',null,'bar '+cls);bar.style.width=(Math.abs(amount)/scale*100)+'%';bar.title=money(amount);
   if(amount<0){bar.style.border='1px dashed currentColor';bar.style.background='transparent';}
   track.append(bar);
  }
  canvas.append(row);
 }
 host.append(canvas);
}
function escapeCSV(value){return '"'+String(value??'').replaceAll('"','""')+'"';}
function safeCell(x){return typeof x==='string'&&/^\s*[=+\-@]/.test(x)?"'"+x:x;}
function csv(ref,summary,depts,months){
 const rows=[['Budget Control Report',ref],['Currency','SAR'],[],['Metric','Amount'],...summary,[],
  ['Department',...Object.values(classes),'Actual'],...depts,[],['Month','Approved Budget','Actual'],...months.map(r=>[formatMonth(r.month),r.budget,r.actual])];
 const url=URL.createObjectURL(new Blob(['\uFEFF'+rows.map(r=>r.map(x=>escapeCSV(safeCell(x))).join(',')).join('\r\n')],{type:'text/csv;charset=utf-8'}));
 const link=node('a');link.href=url;link.download='Budget-Control-'+String(ref).replace(/[^a-z0-9._-]/gi,'_')+'.csv';link.click();setTimeout(()=>URL.revokeObjectURL(url),1000);
}
function show(which){
 view=which;
 for(const tab of document.querySelectorAll('[data-view]')){
  tab.setAttribute('aria-pressed',String(tab.dataset.view===which));
  q(tab.dataset.view).hidden=tab.dataset.view!==which;
 }
}
const owns=plan=>plan.created_by===data.actor;
function canEdit(plan){return data.roles.edit&&(!plan||(plan.status==='draft'&&owns(plan)));}
function openDraft(plan,kind){
 if(!discardCheck())return;
 if(!plan&&!data.roles.edit)return;
 const existing=approved('budget'),version=approved(kind);
 const from=plan||((kind==='budget')?version:null);
 draft={id:plan?.id||null,kind:plan?.kind||kind,lock_version:plan?.lock_version??null,readonly:!canEdit(plan),
  contract_type:from?.contract_type||existing?.contract_type||'build_operate',as_of:plan?.as_of||today(),
  assumption:plan?.assumption||'',lines:structuredClone(from?.lines||[]),dirty:false,note:''};
 show('plans');renderPlans();
}
function discardCheck(){
 return !draft?.dirty||window.confirm('Discard unsaved changes in this plan?');
}
function lineFor(kind,type){
 return {department_id:data.departments[0]?.id,month:today().slice(0,7)+'-01',
  package:({build_operate:'Construction',industrial:'Fabrication',supply:'Procurement',services:'Field Services'})[type]||'',
  description:'',cost_class:'variable',bucket:kind==='forecast'?'uncommitted':'budget',quantity:'1',unit:'EA',rate:'',basis:''};
}
function renderPlans(){
 const host=q('versions');host.replaceChildren();
 q('new-budget').hidden=!data.roles.edit;q('new-forecast').hidden=!data.roles.edit;
 for(const kind of Object.keys(kinds)){
  const btn=q('new-'+kind);btn.disabled=data.plans.some(p=>p.kind===kind&&p.status!=='approved');
  btn.onclick=()=>openDraft(null,kind);
 }
 if(!data.plans.length)host.append(node('p','No plan versions. Create a draft to begin.','quiet'));
 else host.append(table(['Version','Project model','Status','Cut-off','Total (SAR)','Action'],data.plans.map(p=>[
  kinds[p.kind]+' V'+p.revision,contracts[p.contract_type],stages[p.status],p.as_of,money(totals(p.lines)),
  button(p.status==='draft'&&owns(p)?'Open Draft':'View Version',()=>openDraft(p,p.kind))
 ])));
 const editor=q('plan-editor');editor.replaceChildren();
 if(!draft)return;
 const plan=data.plans.find(p=>p.id===draft.id),w=node('div',null,'editor-section');
 const ro=draft.readonly;
 w.append(node('h3',kinds[draft.kind]+(plan?' V'+plan.revision:' · New Draft')));
 const control=(tag,type,value,onchange,disabled=ro)=>{
  const field=node(tag);if(type)field.type=type;field.value=value??'';field.disabled=disabled;
  field.oninput=()=>onchange(field.value);return field;
 };
 const change=(k,val)=>{draft[k]=val;draft.dirty=true;};
 const row=node('div',null,'plan-fields'),model=pick(contracts,draft.contract_type);model.disabled=ro;model.onchange=()=>{change('contract_type',model.value);renderPlans();};
 row.append(label('Project Model',model),label(draft.kind==='forecast'?'Forecast Cut-off':'Planning Date',control('input','date',draft.as_of,v=>change('as_of',v))),
  label('Assumptions / Contract Notes',control('textarea',null,draft.assumption,v=>change('assumption',v))));
 w.append(row);
 const hints={
  build_operate:'Use separate Construction and Operation packages. Record end-of-lease ownership, terminal payment and residual assumptions.',
  industrial:'Build work packages for engineering, fabrication, installation and testing. Separate change orders from the original scope.',
  supply:'Separate purchase price, freight, insurance and clearance. Record the currency and exchange-rate basis in the notes.',
  services:'Use the agreed service unit and estimated volume. Separate mobilization and fixed monthly crew costs from per-unit costs.'
 };
 w.append(node('p',hints[draft.contract_type],'quiet'));
 if(draft.kind==='forecast')w.append(node('p','Enter remaining amounts only. Open commitments must be net of already recorded costs. Use the quote link as a reference, not as proof of commitment.','quiet'));
 const total=node('strong'),updateTotal=()=>{total.textContent='Plan total: '+money(draft.lines.reduce((a,l)=>a+Math.round((Number(l.quantity)*Number(l.rate)||0)*100),0)/100);};
 const depts=Object.fromEntries(data.departments.map(x=>[x.id,x.name]));
 const entries=draft.lines.map((l,index)=>{
  const textInput=(k,type='text')=>{const el=control('input',type,k==='month'?formatMonth(l[k]):l[k],v=>{
   l[k]=k==='month'?(v?v+'-01':''):v;draft.dirty=true;updateTotal();amount.textContent=linePrice(l);
  });el.dataset.field=k;el.setAttribute('aria-label',k.replaceAll('_',' ')+' line '+(index+1));
  if(type==='number'){el.step='0.0001';el.min=k==='quantity'?'0.0001':'0';}return el;};
  const choose=(k,opts)=>{const s=pick(opts,l[k]);s.disabled=ro;s.setAttribute('aria-label',k.replaceAll('_',' ')+' line '+(index+1));s.onchange=()=>{l[k]=s.value;draft.dirty=true;};return s;};
  const amount=node('span',linePrice(l));
  return [choose('department_id',depts),textInput('month','month'),textInput('package'),textInput('description'),
   choose('cost_class',classes),...(draft.kind==='forecast'?[choose('bucket',buckets)]:[]),
   textInput('quantity','number'),textInput('unit'),textInput('rate','number'),textInput('basis'),amount,
   ...(ro?[]:[button('Remove',()=>{draft.lines.splice(index,1);draft.dirty=true;renderPlans();},'danger')])];
 });
 const bundle=table(['Department','Month','Work Package','Description','Cost Class',...(draft.kind==='forecast'?['Forecast Bucket']:[]),'Quantity','Unit','Rate (SAR)','Basis / Source','Amount',...(ro?[]:['Actions'])],entries);
 bundle.querySelector('table').className='editor-grid';w.append(bundle,total);updateTotal();
 const actions=node('div',null,'actions');
 const refreshNote=control('textarea',null,draft.note,v=>draft.note=v,false);
 if(!ro||plan?.status==='project_review'||plan?.status==='finance_review')w.append(label('Workflow Note (required for return and forecast submission)',refreshNote));
 if(plan?.events?.length){
  const h=node('details');h.append(node('summary','Version history'),table(['Action','Person','Date','Note'],plan.events.map(e=>[e.action,e.name||'—',e.at?.slice(0,10),e.note])));
  w.append(h);
 }
 if(!ro){
  actions.append(button('Add Line',()=>{draft.lines.push(lineFor(draft.kind,draft.contract_type));draft.dirty=true;renderPlans();}),
   button('Save Draft',()=>write('save'),'primary'));
  if(plan&&data.reviewer_assigned)actions.append(button('Send to Project Manager',()=>write('submit')));
  if(plan&&!data.reviewer_assigned)w.append(node('p','Assign a Project Manager on the shared Client Purchase Request before submitting.','quiet'));
 }
 if(plan?.status==='project_review'&&data.roles.review&&!owns(plan))actions.append(button('Return to Creator',()=>write('return')),button('Send to Finance',()=>write('review'),'primary'));
 if(plan?.status==='finance_review'&&data.roles.finance&&!owns(plan)&&plan.reviewer!==data.actor)
  actions.append(button('Return to Creator',()=>write('return')),button('Approve & Lock',()=>write('approve'),'primary'));
 actions.append(button('Close',()=>{if(discardCheck()){draft=null;renderPlans();}}));w.append(actions);editor.append(w);
}
function linePrice(l){return l.rate===''||l.quantity===''?'—':money(Math.round(Number(l.rate)*Number(l.quantity)*100)/100);}
function validateLines(){
 if(!draft.as_of||!draft.contract_type)throw Error('Enter a project model and plan date.');
 if(draft.lines.length>1000)throw Error('Enter no more than 1,000 lines.');
 for(let i=0;i<draft.lines.length;i++){
  const l=draft.lines[i],tag='Line '+(i+1)+': ';
  if(!l.department_id||!l.month||!l.package?.trim()||!l.description?.trim()||!l.unit?.trim())throw Error(tag+'department, month, work package, description and unit are required.');
  if(!Number.isFinite(Number(l.quantity))||Number(l.quantity)<=0||l.rate===''||!Number.isFinite(Number(l.rate))||Number(l.rate)<0)throw Error(tag+'enter a positive quantity and a non-negative rate.');
 }
}
async function write(action){
 if(busy||!draft)return;
 if(action!=='save'&&draft.dirty){notice('Save the latest draft changes before sending.',true);return;}
 if(action==='approve'&&!confirm('Approve and permanently lock this version?'))return;
 let payload;
 if(action==='save'){try{validateLines();}catch(e){notice(e.message,true);return;}}
 payload={p_order:data.request.id,p_action:action,p_kind:draft.kind,p_plan:draft.id,p_version:draft.lock_version,
  p_data:action==='save'?{contract_type:draft.contract_type,as_of:draft.as_of,assumption:draft.assumption,lines:draft.lines,note:draft.note}:{note:draft.note}};
 busy=true;q('workspace').inert=true;q('request').disabled=true;q('demo').disabled=true;q('refresh').disabled=true;
 try{
  const id=demo?demoWrite(payload):await rpc('write',payload);
  draft=null;
  if(!demo)data=await rpc('read',{p_order:payload.p_order});
  render();
  if(action==='save'){const plan=data.plans.find(p=>p.id===id);if(plan)openDraft(plan,plan.kind);}
  notice(action==='save'?'Draft saved. Nothing was sent.':action==='approve'?'Version approved and locked.':'Workflow updated.');
 }catch(error){notice(error.message,true);}
 finally{busy=false;q('workspace').inert=false;q('request').disabled=demo;q('demo').disabled=false;q('refresh').disabled=false;}
}
function renderLedger(){
 const entry=q('transaction-entry'),register=q('transaction-register');
 entry.replaceChildren();register.replaceChildren();
 const ledger=data.ledger||[];
 if(data.ledger_total>250)register.append(node('p','Showing the most recent 250 of '+data.ledger_total+' transactions. Summary totals include all records.','quiet'));
 register.append(ledger.length?table(['Type','Date','Department','Reference','Line','Cost Class','Invoice Link','Amount'],ledger.map(l=>[
  ledgerKinds[l.kind],l.booked_on,nameDept(l.department_id),l.reference,l.source_line,classes[l.cost_class],l.invoice_reference,money(l.amount)
 ])):node('p','No transactions posted.','quiet'));
 if(!data.roles.edit&&!data.roles.finance)return;
 if(demo){entry.append(node('p','Sample transactions are read-only in the isolated demo. Connect with an authorized account to post.', 'quiet'));return;}
 const form=node('form',null,'editor-section'),fields=node('div',null,'plan-fields');
 const kindsAllowed=Object.fromEntries(Object.entries(ledgerKinds).filter(([k])=>k==='cost'?data.roles.edit:data.roles.finance));
 const kind=pick(kindsAllowed),dept=pick(Object.fromEntries(data.departments.map(x=>[x.id,x.name])));
 const cls=pick(classes),when=node('input'),amount=node('input'),ref=node('input'),expected=node('input'),invoice=node('input'),line=node('input');
 Object.assign(when,{type:'date',value:today(),required:true});Object.assign(amount,{type:'number',min:'0.01',step:'0.01',required:true});
 Object.assign(ref,{required:true,maxLength:120});Object.assign(expected,{type:'date'});line.value='1';line.maxLength=48;invoice.maxLength=120;
 const lDept=label('Department',dept),lClass=label('Cost Class',cls),lInvoice=label('Matching Issued Invoice Reference',invoice),lExpected=label('Expected Receipt Date',expected);
 fields.append(label('Transaction Type',kind),label('Date',when),label('Source Reference',ref),label('Source Line',line),label('Amount (SAR)',amount),lDept,lClass,lInvoice,lExpected);
 const showFields=()=>{
  lDept.hidden=!['cost','payment'].includes(kind.value);
  lClass.hidden=kind.value!=='cost';
  lInvoice.hidden=kind.value!=='receipt';invoice.required=!lInvoice.hidden;
  lExpected.hidden=kind.value!=='invoice';when.max=kind.value==='planned_billing'?'':today();
 };
 kind.onchange=showFields;showFields();
 const post=node('button','Post Transaction','primary');post.type='submit';
 form.onsubmit=e=>{
  e.preventDefault();void postLedger([{kind:kind.value,department_id:lDept.hidden?null:dept.value,cost_class:lClass.hidden?null:cls.value,
   booked_on:when.value,amount:amount.value,reference:ref.value,source_line:line.value,
   expected_on:lExpected.hidden?null:expected.value,invoice_reference:lInvoice.hidden?null:invoice.value}]);
 };
 form.append(fields,post);entry.append(form);
 if(!data.roles.edit)return;
 const bulk=node('details',null,'editor-section');bulk.append(node('summary','Paste Actual Costs from Excel'));
 bulk.append(node('p','Paste up to 300 rows without a header. Columns: Date (YYYY-MM-DD), Department Name, Source Reference, Source Line, Amount (SAR), Cost Class (fixed, variable, mixed, capital). Preview the batch before posting.','quiet'));
 const paste=node('textarea');paste.rows=4;paste.setAttribute('aria-label','Excel cost rows');
 const preview=node('div');let pending=[];
 const previewAction=button('Preview Batch',()=>{
  try{
   const rows=paste.value.trim().split(/\r?\n/);
   if(!paste.value.trim()||rows.length>300)throw Error('Paste 1 to 300 rows.');
   pending=rows.map((r,i)=>{
    const [date,department,reference,source,amount,costClass,...rest]=r.split('\t').map(x=>x.trim());
    const d=data.departments.find(x=>x.name.toLowerCase()===department?.toLowerCase());
    if(rest.length||!d||!/^\d{4}-\d{2}-\d{2}$/.test(date)||!reference||!source||
      !/^\d+(?:\.\d{1,2})?$/.test(amount||'')||!(Number(amount)>0)||!Object.hasOwn(classes,costClass||''))
      throw Error('Check the date, department, reference, line, amount and cost class in row '+(i+1)+'.');
    return {kind:'cost',department_id:d.id,booked_on:date,reference,source_line:source,amount,cost_class:costClass};
   });
   preview.replaceChildren(node('p',pending.length+' rows · '+money(pending.reduce((n,r)=>n+Number(r.amount),0))),
    table(['Date','Department','Reference','Line','Amount','Class'],pending.slice(0,25).map(r=>[r.booked_on,nameDept(r.department_id),r.reference,r.source_line,money(r.amount),classes[r.cost_class]])),
    button('Post Previewed Batch',()=>{if(pending.length)void postLedger(pending);},'primary'));
  }catch(e){pending=[];preview.replaceChildren(node('p',e.message));}
 });
 paste.oninput=()=>{pending=[];preview.replaceChildren();};
 bulk.append(paste,previewAction,preview);entry.append(bulk);
}
async function postLedger(rows){
 if(busy||demo||!data?.request)return;
 if(!confirm('Post '+rows.length+' transaction(s) to this request? Posted records are locked.'))return;
 const order=data.request.id;busy=true;q('workspace').inert=true;q('request').disabled=true;q('demo').disabled=true;q('refresh').disabled=true;
 try{
  const count=await rpc('post',{p_order:order,p_rows:rows});
  data=await rpc('read',{p_order:order});render();notice(count+' transaction(s) posted.');
 }catch(e){notice(e.message,true);}
 finally{busy=false;q('workspace').inert=false;q('request').disabled=false;q('demo').disabled=false;q('refresh').disabled=false;}
}
function addPricingEstimate(offer){
 const existing=data.plans.find(p=>p.kind==='budget'&&p.status!=='approved')||null;
 if(!canEdit(existing)||demo)return;
 const department=data.departments.find(d=>d.name===offer.department);
 const qty=Number(offer.quantity),rate=Number(offer.net_unit_price_sar);
 if(!department||offer.quantity==null||offer.net_unit_price_sar==null||!Number.isFinite(qty)||qty<=0||!Number.isFinite(rate)||rate<0){
  notice('The award cannot be copied. Verify the source quantity, rate and department.',true);return;
 }
 if(draft?.dirty&&draft.kind!=='budget'){notice('Save or close your current forecast draft before adding this award.',true);return;}
 if(!draft||draft.kind!=='budget'||draft.readonly)openDraft(existing,'budget');
 if(!draft||draft.kind!=='budget'||draft.readonly)return;
 const basis='Pricing estimate · '+offer.comparison_no+' · Line '+offer.line_no;
 if(draft.lines.some(l=>l.basis===basis)){notice('This pricing line is already in the budget draft.',true);return;}
 draft.lines.push({...lineFor('budget',draft.contract_type),department_id:department.id,package:'Procurement',
  description:offer.description||offer.original_description,quantity:qty,unit:offer.unit,rate,basis});
 draft.dirty=true;show('plans');renderPlans();notice('Copied as an unsaved budget estimate. Review the cost class and month before saving.');
}
function render(){
 q('portfolio').hidden=!!data||!catalog.length;
 if(!data){
  q('workspace').hidden=true;
  const approvedRequests=catalog.filter(r=>r.budget!=null);
  q('portfolio-data').replaceChildren(node('p',
   catalog.length+' visible requests · '+approvedRequests.length+' with an approved budget · '+money(approvedRequests.length?totals(approvedRequests.map(r=>({amount:r.budget}))):null)+' approved in total.'),
   table(['Request','Project','Status','Approved Version','Approved Budget','Plans In Progress','Action'],
    catalog.map(o=>[o.reference,o.project,o.closed?'Closed':'Open',o.budget_revision==null?'—':'V'+o.budget_revision,money(o.budget),o.open_plans,
     button('Open',()=>loadRequest(o.id))])));
  return;
 }
 q('workspace').hidden=false;
 q('request-ref').textContent=data.request.reference;
 q('project').textContent=data.request.project;
 q('customer').textContent=[data.request.customer,money(data.request.value)].filter(Boolean).join(' · ');
 q('scope').textContent=demo?'DEMO ONLY':data.request.closed?'Closed request':'Shared Client Purchase Request';
 dashboard();renderPlans();renderLedger();show(view);
 q('pricing-note').textContent=data.pricing_available?
  'Finance-approved offers from the same request. Vendor PO issuance is shown separately. Offer values are not added to actuals or open commitments. '+(data.pricing_in_progress_count||0)+' quoted lines are still in progress.':
  'The current account has no Supplier Pricing access for all request departments. No quote values are shown.';
 const p=data.pricing_approved||[];
 const canCopy=!demo&&canEdit(data.plans.find(plan=>plan.kind==='budget'&&plan.status!=='approved')||null);
 q('pricing-grid').replaceChildren(p.length?table(['Comparison','Department','Approved Item','Suppliers','Quantity','Award value','Stage',...(canCopy?['Planning']:[])],p.map(r=>[
  r.comparison_no,r.department,r.description,(r.supplier_names||[]).join(', '),r.quantity+' '+r.unit,money(r.line_total_sar),r.issued_at?'Vendor PO Recorded':'Finance Approved',
  ...(canCopy?[button('Copy to Budget Draft',()=>addPricingEstimate(r))]:[])
 ])):node('p','No available approved pricing lines.','quiet'));
 const cashHost=q('cash-grid');cashHost.replaceChildren(data.cash.length?table(['Month','Planned Billing','Issued Invoices','Collected','Paid','Net Cash Movement'],data.cash.map(r=>[
  formatMonth(r.month),money(r.planned),money(r.billed),money(r.collected),money(r.paid),money(r.collected-r.paid)
 ])):node('p','No billing or cash movements available for the request.','quiet'));
 const collectible=data.receivables||[];
 cashHost.append(node('h3','Open issued invoices · expected collection'),
  collectible.length?table(['Invoice','Issued','Expected Receipt','Outstanding (SAR)'],collectible.map(r=>[r.invoice,r.issued_date,r.expected_date,money(r.outstanding)])):
   node('p','No issued invoices with an outstanding balance.','quiet'));
}
async function loadCatalog(preferred=''){
 const run=++ticket;
 notice('Loading authorized requests…');
 try{
  const list=await rpc('catalog');
  if(run!==ticket||demo)return;
  catalog=Array.isArray(list)?list:[];
  q('request').replaceChildren(new Option('Select a request',''),...catalog.map(o=>new Option(o.reference+' · '+o.project+(o.closed?' · Closed':''),o.id)));
  if(catalog.some(o=>String(o.id)===String(preferred)))await loadRequest(preferred);
  else{data=null;render();notice(catalog.length?'Select a Client Purchase Request.':'No requests with full department access. Set up your request in Shared Data first.');}
 }catch(error){if(run===ticket&&!demo)notice(error.message+' The isolated demo is still available.',true);}
}
async function loadRequest(id){
 const run=++ticket;
 q('request').value=id;data=null;draft=null;render();
 if(!id){notice('Select a Client Purchase Request.');return;}
 notice('Loading budget control information…');
 try{
  const result=await rpc('read',{p_order:Number(id)});
  if(run!==ticket||demo)return;
  if(!result?.request)throw Error('Request unavailable.');
  data=result;render();notice('');
 }catch(error){if(run===ticket&&!demo)notice(error.message,true);}
}
function fixture(){
 const month=today().slice(0,7)+'-01',m=(id,p,d,c,b,a)=>({department_id:id,month,package:p,description:d,cost_class:c,bucket:b,quantity:1,unit:'LOT',rate:a,amount:a,basis:'Synthetic demo'});
 return {request:{id:0,reference:'DEMO-CPR-001',project:'Industrial water treatment · build & operate',customer:'Synthetic customer',value:240000},actor:'creator',
  reviewer_assigned:true,roles:{edit:true},departments:[{id:1,name:'Fabrication'},{id:2,name:'Operations'}],
  actual:[{department_id:1,month,cost_class:'capital',amount:40000},{department_id:2,month,cost_class:'fixed',amount:12000}],actual_unmapped_count:0,
  ledger:[{kind:'cost',booked_on:today(),department_id:1,reference:'DEMO-COST-01',source_line:'1',cost_class:'capital',amount:40000}],ledger_total:1,
  cash:[{month,planned:15000,billed:12000,collected:8000,paid:32000}],receivables:[{invoice:'DEMO-INV-01',issued_date:today(),expected_date:today(),outstanding:4000}],forecast_cutoff:today(),actual_at_forecast:52000,
  pricing_available:true,pricing_in_progress_count:1,pricing_approved:[{comparison_no:'DEMO-FAB-01',department:'Fabrication',description:'Filter skid supply',supplier_names:['Demo supplier'],quantity:1,unit:'LOT',line_total_sar:27000,issued_at:today()}],
  plans:[{id:'demo-budget',kind:'budget',revision:1,as_of:today(),contract_type:'build_operate',status:'approved',lock_version:1,
   lines:[m(1,'Construction','Filter skid','capital','budget',70000),m(2,'Operation','Service team','fixed','budget',30000)],events:[]},
  {id:'demo-forecast',kind:'forecast',revision:1,as_of:today(),contract_type:'build_operate',status:'approved',lock_version:1,
   lines:[m(1,'Construction','Outstanding orders','capital','open_commitment',25000),m(2,'Operation','Remaining service','variable','uncommitted',33000)],events:[]}]};
}
function demoWrite(x){
 let p=data.plans.find(p=>p.id===x.p_plan);
 if(x.p_action==='save'){
  if(!p){p={id:crypto.randomUUID(),kind:x.p_kind,revision:1+Math.max(0,...data.plans.filter(a=>a.kind===x.p_kind).map(a=>a.revision)),status:'draft',created_by:data.actor,lock_version:0,events:[]};data.plans.unshift(p);}
  Object.assign(p,{as_of:x.p_data.as_of,assumption:x.p_data.assumption,contract_type:x.p_data.contract_type,
   lines:x.p_data.lines.map(l=>({...l,amount:Math.round(Number(l.quantity)*Number(l.rate)*100)/100}))});
 }else{
  if(x.p_action==='submit'&&!p.lines.length)throw Error('Add at least one line.');
  if(x.p_action==='return'&&!x.p_data.note?.trim())throw Error('Enter a return reason.');
  if(x.p_action==='review')p.reviewer=data.actor;
  Object.assign(p,{status:({submit:'project_review',review:'finance_review',approve:'approved',return:'draft'})[x.p_action]});
 }
 p.lock_version++;
 p.events.push({name:'Demo '+demoRole,action:x.p_action,note:x.p_data.note,at:today()});
 return p.id;
}
q('demo').onclick=()=>{
 if(!discardCheck())return;
 ++ticket;draft=null;demo=!demo;q('request').disabled=demo;view='overview';
 q('demo').textContent=demo?'Exit isolated demo':'Try isolated demo';
 q('demo-role')?.remove();
 if(!demo){data=null;render();void loadCatalog();return;}
 data=fixture();demoRole='creator';
 const select=pick({creator:'Creator',reviewer:'Project Manager',finance:'Finance'},demoRole);
 const wrap=label('Demo role only',select);wrap.id='demo-role';q('demo').before(wrap);
 select.onchange=()=>{if(!discardCheck()){select.value=demoRole;return;}demoRole=select.value;draft=null;data.actor=demoRole;
  data.roles={edit:demoRole==='creator',review:demoRole==='reviewer',finance:demoRole==='finance'};render();};
 render();notice('Synthetic data only. Demo changes stay in this page and are never written to Supabase.');
};
q('request').onchange=()=>{if(discardCheck())void loadRequest(q('request').value);else q('request').value=data?.request.id||'';};
q('refresh').onclick=()=>{if(demo){notice('Demo data is local. To reset it, exit and reopen the demo.');return;}if(discardCheck())void loadCatalog(q('request').value);};
q('print').onclick=()=>window.print();
for(const tab of document.querySelectorAll('[data-view]'))tab.onclick=()=>show(tab.dataset.view);
window.addEventListener('beforeunload',event=>{if(draft?.dirty){event.preventDefault();event.returnValue='';}});
void loadCatalog(new URLSearchParams(location.search).get('request')||'');
})();
