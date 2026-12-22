/* Master Budget: read-only project consolidation and separate non-project schedule.
   Financial inputs use SAR integer cents; no accounting postings or automatic approvals. */
(function(root){
'use strict';
const txt=v=>String(v??'').trim(), id=v=>txt(v), norm=v=>txt(v).toLocaleLowerCase('en');
const add=(a,b)=>({plan:a.plan+b.plan,actual:a.actual+b.actual});
const pair=()=>({plan:0,actual:0});
const allKinds=['project','department','company','group'];
const names={project:'Project',department:'Department',company:'Company',group:'Group of companies'};
const financialKeys=['invoicePlan','invoiceActual','advancePlan','advanceActual','expect','received','unscheduled'];
const financialZero=()=>Object.fromEntries(financialKeys.map(k=>[k,0]));
const safeCents=v=>{const n=Number(v);if(!Number.isSafeInteger(n))throw Error('An amount is not in valid SAR cents.');return n;};
const costPair=(m,k,l,v)=>{const f=m.get(k)||pair();f[l]+=safeCents(v);m.set(k,f);};
const canon=(v)=>JSON.stringify(v,(_,x)=>x&&typeof x==='object'&&!Array.isArray(x)?Object.keys(x).sort().reduce((a,k)=>(a[k]=x[k],a),{}):x);
const scopeCompany=(ctx,c)=>ctx.companies.find(x=>id(x.id)===id(c));
const depKey=(c,d)=>id(c)+'/'+id(d);
const has=(a,k)=>(a||[]).includes(k);
function checkedRecords(ctx,saved,kind,approvedOnly){
 const k=kind==='group'?'company':kind;
 const source=new Map(saved.map(o=>[id(o.id),o]));
 const full=new Set(ctx.companies.filter(x=>x.companyComplete).map(x=>id(x.id)));
 return ctx.budgets.filter(m=>has(m.reportKinds,k)&&(kind!=='group'||full.has(id(m.companyId)))).map(m=>{
  const o=source.get(id(m.id));
  if(!o||o.version!==m.version||!has(o.mayViewReportKinds,k))throw Error('Master Budget records changed. Refresh the shared register.');
  return {m,o};
 }).filter(({o})=>o.workflow!=='archived'&&(!approvedOnly||o.workflow==='approved'));
}
function partition(ctx,records,kind){
 const m=new Map();
 const ensure=(key,label,companyIds=[],departmentId='')=>{
  if(!m.has(key))m.set(key,{key,label,companyIds,departmentId,records:[],extras:[]});
  const bucket=m.get(key);for(const c of companyIds)if(!bucket.companyIds.includes(c))bucket.companyIds.push(c);
  return bucket;
 };
 if(kind==='company')for(const c of ctx.companies.filter(c=>has(c.reportKinds,'company')))ensure(id(c.id),c.name,[id(c.id)]);
 if(kind==='department')for(const d of ctx.departments.filter(d=>has(d.reportKinds,'department')))ensure(depKey(d.companyId,d.id),scopeCompany(ctx,d.companyId)?.name+' · '+d.name,[id(d.companyId)],id(d.id));
 if(kind==='group')ensure('group','Authorized complete companies',ctx.companies.filter(c=>c.companyComplete).map(c=>id(c.id)));
 for(const rec of records){
  const c=id(rec.m.companyId),co=scopeCompany(ctx,c),p=id(rec.m.projectId),dep=id(rec.m.ownerDepartmentId);
  if(!co)throw Error('Company identity is unavailable for an authorized budget.');
  if(kind==='project'){
   const key=p?'project:'+p:'budget:'+id(rec.o.id),label=(rec.m.project||rec.o.project||'Unregistered project')+' · '+(rec.m.customer||rec.o.customer||'No customer');
   ensure(key,label,[c]).records.push(rec);
  }else if(kind==='department'){
   for(const ds of rec.m.departmentIds||[dep]){const b=m.get(depKey(c,ds));if(b)b.records.push(rec);}
  }else if(kind==='company'){const b=m.get(c);if(b)b.records.push(rec);}
  else if(m.get('group').companyIds.includes(c))m.get('group').records.push(rec);
 }
 // No project-level allocation of standalone expenses. Department and company-level schedules are independent.
 if(kind!=='project')for(const e of ctx.extras){
  const c=id(e.companyId),d=id(e.departmentId),co=scopeCompany(ctx,c);
  if(kind==='department'){const b=m.get(depKey(c,d));if(b)b.extras.push(e);}
  else if(kind==='company'&&co?.companyComplete){const b=m.get(c);if(b)b.extras.push(e);}
  else if(kind==='group'&&m.get('group').companyIds.includes(c))m.get('group').extras.push(e);
 }
 return [...m.values()].sort((a,b)=>a.label.localeCompare(b.label));
}
function refKey({m,o}){return m.orderId?'order:'+id(m.orderId):m.projectId&&m.customerId?'preliminary:'+id(m.projectId)+'/'+id(m.customerId):'budget:'+id(o.id);}
function findReportDepartment(ctx,m,line){
 const raw=norm(line.r?.department);
 const matches=ctx.departments.filter(d=>id(d.companyId)===id(m.companyId)&&norm(d.name)===raw&&m.departmentIds.map(id).includes(id(d.id)));
 if(matches.length===1)return id(matches[0].id);
 return !raw&&m.departmentIds.length===1?id(m.departmentIds[0]):null;
}
function matchingInternal(rows){
 const map=new Map(),matched=pair(),matchedIds=new Set(),unresolved=[];
 for(const x of rows.filter(x=>x.internal)){
  if(!x.counterpartyCompanyId||!x.internalReference){unresolved.push(x);continue;}
  const key=canon([[id(x.companyId),id(x.counterpartyCompanyId)].sort(),norm(x.internalReference),x.month,x.lane]);
  if(!map.has(key))map.set(key,[]);map.get(key).push(x);
 }
 for(const items of map.values()){
  const costs=items.filter(x=>x.direction==='cost'),income=items.filter(x=>x.direction==='income');
  if(costs.length===1&&income.length===1&&id(costs[0].companyId)===id(income[0].counterpartyCompanyId)&&id(income[0].companyId)===id(costs[0].counterpartyCompanyId)&&safeCents(costs[0].cents)===safeCents(income[0].cents)){
   matched[costs[0].lane]+=safeCents(costs[0].cents);matchedIds.add(id(costs[0].id));matchedIds.add(id(income[0].id));
  }else unresolved.push(...items);
 }
 return {matched,matchedIds,unresolved};
}
function referenceFinancials(records,range,deps,options){
 const groups=new Map(), financial=financialZero(), unallocated=[], headerUnknown=[], header=pair();
 for(const x of records){const k=refKey(x);if(!groups.has(k))groups.set(k,[]);groups.get(k).push(x);}
 for(const [key,items] of groups){
  const values=items.map(x=>deps.budgetValue(x.o)).filter(x=>x!==null&&x!==undefined).map(x=>safeCents(Math.round(Number(x)*100)));
  const canonical=items.map(x=>x.m.orderContractCents).filter(v=>v!==null&&v!==undefined).map(safeCents);
  if(canonical.length&&new Set(canonical).size===1)header.plan+=canonical[0];
  else if(items.length===1&&values.length===1&&!canonical.length)header.plan+=values[0];
  else headerUnknown.push(key);
  // Independent budget headers may repeat the whole commercial schedule. Never sum overlapping order schedules.
  // Accept one source or identical full records only. Unresolved splits get a warning and excluded from known totals.
  for(const lane of ['plan','actual']){
   const data=items.map(({o})=>({o,bill:o.data?.[lane]?.billing||[]})).filter(x=>x.bill.length);
   const signature=row=>canon(row.map(r=>canon(r)).sort());
   const conflict=data.length>1&&new Set(data.map(x=>signature(x.bill))).size>1;
   if(conflict||(key.startsWith('preliminary:')&&items.length>1&&data.length>1)){
    unallocated.push({key,lane,reason:'Overlapping or different billing records for the same reference'});continue;
   }
   if(!data.length)continue;
   const source=data[0].o;
   if(options.department){
    const company=scopeCompany(options.ctx,items[0].m.companyId);
    const shares=deps.departmentShares(source);
    const explicitlyAllocated=shares.length>1&&!shares.some(x=>x.key==='__pending_department_allocation__')&&shares.every(x=>x.bps!=null);
    // Never treat independent departmental copies of a full client order as separate departmental revenue.
    if(!company?.companyComplete||items.length>1&&!explicitlyAllocated){unallocated.push({key,lane,reason:'Department billing allocation not confirmed'});continue;}
   }
   const t=deps.analytics([source],options.department||'',range).tot;
   const keys=lane==='plan'?['invoicePlan','advancePlan','expect','unscheduled']:['invoiceActual','advanceActual','received'];
   for(const k of keys)financial[k]+=safeCents(t[k]||0);
  }
 }
 return {financial,contractKnown:header.plan,headerUnknown,unallocated};
}
function summarize(ctx,bucket,allRecords,kind,range,deps,approvedOnly){
 const costs=new Map(),computed=new Map(),extras=new Map(),extraIncome=pair(),unknown=[];let actualCount=0;
 const unassigned=pair(),seenIds=new Set();
 for(const {m,o} of bucket.records){
  if(seenIds.has(id(o.id)))continue;seenIds.add(id(o.id));
  if(o.currency&&txt(o.currency).toUpperCase()!=='SAR')throw Error('A project budget has an unavailable SAR conversion.');
  if(Object.values(o.data?.actual||{}).some(v=>Array.isArray(v)&&v.length))actualCount++;
  for(const lane of ['plan','actual'])for(const line of deps.costLines(o,lane).lines){
   const v=deps.filteredCents(line,range);if(!v)continue;
   if(kind==='department'){
    const d=findReportDepartment(ctx,m,line);
    if(!d){unassigned[lane]+=v;continue;}
    if(d!==bucket.departmentId)continue;
   }
   const allocated=has(['admin','finance','reserve'],line.key);
   costPair(allocated?computed:costs,line.key,lane,v);
  }
 }
 if(unassigned.plan||unassigned.actual)unknown.push('Some old cost lines do not resolve to a canonical department; omitted from this department.');
 const totalMap=m=>[...m.values()].reduce(add,pair());
 const project=totalMap(costs),allocations=totalMap(computed);
 // Group internal elimination is reversible, and occurs only in report totals, never in source documents.
 const internal=kind==='group'?matchingInternal(bucket.extras):{matched:pair(),matchedIds:new Set(),unresolved:[]};
 const visibleExtras=bucket.extras.filter(x=>!internal.matchedIds.has(id(x.id)));
 for(const e of visibleExtras){
  if(e.direction==='income')extraIncome[e.lane]+=safeCents(e.cents);
  else costPair(extras,(e.departmentId?'department:' : 'common:')+e.category,e.lane,e.cents);
 }
 const overhead=totalMap(extras);
 const total=kind==='project'?add(project,allocations):add(project,overhead);
 if(kind!=='project'){
  if(!bucket.extras.length)unknown.push('No non-project expense schedule entered; overhead is unknown, not confirmed zero.');
  else if(!bucket.extras.some(x=>x.lane==='plan')||!bucket.extras.some(x=>x.lane==='actual'))unknown.push('Non-project estimated or actual expense coverage is missing.');
 }
 if(kind==='company'&&bucket.companyIds.some(c=>!scopeCompany(ctx,c)?.companyComplete))unknown.push('Partial company report scope. Common overhead and company-wide totals are unavailable.');
 if(kind==='department'&&!scopeCompany(ctx,bucket.companyIds[0])?.companyComplete)unknown.push('Authorized department report only. Company-wide completeness cannot be verified.');
 if(kind==='group'){
  if(bucket.companyIds.length<2)unknown.push('Only one or no fully report-authorized company is available.');
  if(internal.unresolved.length)unknown.push(internal.unresolved.length+' internal schedule entries have no matching reciprocal record. They remain included.');
  unknown.push('Only explicitly matched non-project internal items are eliminated; unclassified project intercompany transactions cannot be eliminated.');
 }
 const d=kind==='department'?ctx.departments.find(x=>depKey(x.companyId,x.id)===bucket.key):null;
 // Compare shared references using the whole authorized department set, not only chosen owner.
 const refKeys=new Set(bucket.records.map(refKey));
 const revenueSource=kind==='department'?allRecords.filter(x=>id(x.m.companyId)===bucket.companyIds[0]&&refKeys.has(refKey(x))):bucket.records;
 const revenue=referenceFinancials(revenueSource,range,deps,{department:d?norm(d.name):'',ctx});
 const sales={plan:revenue.financial.invoicePlan+extraIncome.plan,actual:revenue.financial.invoiceActual+extraIncome.actual};
 if(revenue.unallocated.length)unknown.push(revenue.unallocated.length+' billing schedules cannot be safely consolidated; excluded from known billing.');
 if(revenue.headerUnknown.length)unknown.push(revenue.headerUnknown.length+' contract values are missing, conflicting, or unresolved.');
 if(!actualCount&&bucket.records.length)unknown.push('No project actuals entered; zeros are recorded amounts, not evidence that no costs occurred.');
 const profit={plan:sales.plan-total.plan,actual:sales.actual-total.actual};
 return {key:bucket.key,label:bucket.label,companyIds:bucket.companyIds,records:seenIds.size,actualCount,costs,computed,extras,project,allocations,overhead,total,extraIncome,sales,profit,internal,revenue,unknown,approvedOnly,scheduleRows:bucket.extras};
}
function periodRange(year,month=0){
 year=Number(year);month=Number(month||0);
 if(!Number.isInteger(year)||year<2000||year>2200)throw Error('Choose a valid reporting year.');
 if(!Number.isInteger(month)||month<0||month>12)throw Error('Choose a valid reporting month.');
 if(!month)return {from:year+'-01-01',to:year+'-12-31'};
 const m=String(month).padStart(2,'0'),last=new Date(Date.UTC(year,month,0)).getUTCDate();
 return {from:year+'-'+m+'-01',to:year+'-'+m+'-'+last};
}
function periodContext(ctx,range){return {...ctx,extras:ctx.extras.filter(e=>txt(e.month)>=range.from&&txt(e.month)<=range.to)};}
function build(ctx,saved,options,deps){
 if(!allKinds.includes(options.kind))throw Error('Invalid consolidation level.');
 if(options.kind==='group'&&!ctx.companies.some(x=>x.companyComplete))return [];
 const range=periodRange(options.year,options.month);
 const scoped=periodContext(ctx,range),records=checkedRecords(scoped,saved,options.kind,options.approvedOnly);
 return partition(scoped,records,options.kind).map(b=>summarize(scoped,b,records,options.kind,range,deps,options.approvedOnly));
}
// Build the twelve months only on demand and only for the selected entity.
// Reuse expanded cost lines and annual billing analytics; no additional RPC.
function monthlyBreakdown(ctx,saved,options,deps){
 const annual=periodRange(options.year),scoped=periodContext(ctx,annual);
 if(!allKinds.includes(options.kind))throw Error('Invalid consolidation level.');
 if(options.kind==='group'&&!scoped.companies.some(x=>x.companyComplete))return null;
 const records=checkedRecords(scoped,saved,options.kind,options.approvedOnly);
 const groups=partition(scoped,records,options.kind);
 const selected=options.selection?groups.find(b=>b.key===options.selection):groups.length===1?groups[0]:null;
 if(!selected)return null;
 const costs=new WeakMap(),billing=new WeakMap();
 const cached={...deps,costLines:(o,l)=>{
  let lanes=costs.get(o);if(!lanes){lanes=new Map();costs.set(o,lanes);}
  if(!lanes.has(l))lanes.set(l,deps.costLines(o,l));return lanes.get(l);
 },analytics:([o],department,range)=>{
  let byDept=billing.get(o);if(!byDept){byDept=new Map();billing.set(o,byDept);}
  if(!byDept.has(department))byDept.set(department,deps.analytics([o],department,annual));
  const result=byDept.get(department);
  if(!Array.isArray(result.points))return deps.analytics([o],department,range);
  const point=result.points.find(p=>p.month===range.from.slice(0,7));
  // Undated receipts cannot be attributed to any month.
  return {tot:{...financialZero(),...(point||{})}};
 }};
 return Array.from({length:12},(_,i)=>{
  const range=periodRange(options.year,i+1),mc=periodContext(scoped,range),bucket={...selected,extras:selected.extras.filter(e=>txt(e.month)>=range.from&&txt(e.month)<=range.to)};
  const model=summarize(mc,bucket,records,options.kind,range,cached,options.approvedOnly);
  return {month:range.from.slice(0,7),costs:model.total,billing:model.sales,collections:{plan:model.revenue.financial.expect,actual:model.revenue.financial.received},internal:model.internal.matched};
 });
}
const esc=v=>String(v??'').replace(/[&<>"']/g,x=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[x]));
const fmt=v=>new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR',minimumFractionDigits:2}).format(v/100);
const table=(heads,rows)=>'<div class="cost-scroll" tabindex="0"><table class="register"><thead><tr>'+heads.map(x=>'<th>'+esc(x)+'</th>').join('')+'</tr></thead><tbody>'+rows.map(r=>'<tr>'+r.map(x=>'<td>'+esc(x)+'</td>').join('')+'</tr>').join('')+'</tbody></table></div>';
const opt=(v,l,selected)=>'<option value="'+esc(v)+'"'+(v===selected?' selected':'')+'>'+esc(l)+'</option>';
const cmp=(label,p)=>[label,fmt(p.plan),fmt(p.actual),fmt(p.actual-p.plan)];
function detail(m,kind,deps,month=0){
 const items=[...m.costs].map(([k,v])=>cmp(deps.categoryLabel(k)+(v.plan===0&&v.actual>0?(month?' · not planned this month':' · unbudgeted in reporting year'):''),v));
 items.push(cmp('Project costs (before calculated allocation rates)',m.project));
 for(const [k,v] of m.computed)items.push(cmp(deps.categoryLabel(k)+' · '+(kind==='project'?'included':'memo only'),v));
 if(kind!=='project'){
  items.push(cmp('Fully loaded project costs, including calculated allocations (memo only)',add(m.project,m.allocations)));
  for(const [k,v] of m.extras)items.push(cmp(k.replace('common:','Company common · ').replace('department:','Department · '),v));
  items.push(cmp('Non-project external / unmatched expenses',m.overhead));
  if(kind==='group')items.push(cmp('Matched internal expenses and income excluded (memo)',m.internal.matched));
 }
 items.push(cmp('Known included costs',m.total),cmp('Regular billing excluding VAT + non-project internal income',m.sales),cmp('Known billing less included costs (provisional)',m.profit));
 const f=m.revenue.financial;
 return '<section class="panel"><h3>'+esc(m.label)+'</h3><p class="muted">'+m.records+' underlying budget(s); '+m.actualCount+' with recorded actual entries. Source budgets are unchanged.</p>'+
 table(['Category / metric','Estimated','Actual','Actual − Estimate'],items)+
 '<h3>Order, billing and collections</h3><p class="muted">Known contract values are full-life, not period revenue; shared references counted once. Advance invoices excluded from regular sales.</p>'+
 table(['Metric','Estimated','Actual'],[['Known contract value before VAT',kind==='department'?'Not allocated here':fmt(m.revenue.contractKnown),'—'],['Regular billing excl. VAT',fmt(f.invoicePlan),fmt(f.invoiceActual)],['Advance invoicing excl. VAT',fmt(f.advancePlan),fmt(f.advanceActual)],['Net collections excl. VAT',fmt(f.expect),fmt(f.received)],['Unscheduled expected receipts',month?'Not allocated to month':fmt(f.unscheduled),'—']])+
 (m.unknown.length?'<div class="erp-note"><strong>Completeness / reconciliation</strong><ul>'+m.unknown.map(s=>'<li>'+esc(s)+'</li>').join('')+'</ul></div>':'')+'</section>';
}
function open({host,rpc,allowedKinds,deps}){
 let ctx=null,year=String(new Date(Date.now()+10800000).getUTCFullYear()),month=0,showMonthly=false,kind=allowedKinds.includes('company')?'company':allowedKinds.includes('project')?'project':'department',approvedOnly=true,active='',load=0,search='',after=null,previous=[],expenseAfter=null,expensePrevious=[];
 let instance;const alive=()=>!!instance&&host.contains(instance);
 host.innerHTML='<section class="panel" id="master-budget-panel"><h2>Master Budget</h2><p class="muted">Annual or monthly reporting in SAR excluding VAT. This is a consolidation, not a new approved project budget or ERP ledger.</p><div class="grid filter-grid"><label class="field">Reporting year<input id="master-year" type="number" min="2000" max="2200" value="'+year+'"></label><label class="field">Period<select id="master-period"><option value="0">Full year</option>'+Array.from({length:12},(_,i)=>opt(String(i+1),new Intl.DateTimeFormat("en",{month:"long",timeZone:"UTC"}).format(new Date(Date.UTC(2026,i,1))),"0")).join("")+'</select></label><label class="field">Level<select id="master-kind"></select></label><label class="field">Underlying budgets<select id="master-stage"><option value="approved">Approved budgets only</option><option value="all">All active budgets · planning preview</option></select></label><label class="field">Search selection<input id="master-search" type="search" maxlength="150" placeholder="Project, department or company"></label><label class="field">Select group / department / project<select id="master-selection"></select></label></div><div class="actions"><button id="master-prev" disabled>Previous selections</button><button id="master-next" disabled>Next selections</button><button id="master-refresh">Refresh Master Budget</button><button type="button" id="master-monthly-breakdown" aria-expanded="false">12-month comparison</button></div><p id="master-status" class="muted" role="status"></p></section><div id="master-results"></div><section class="panel" id="master-expenses" hidden></section>';
 const E=k=>host.querySelector('#'+k), status=E('master-status');instance=E('master-budget-panel');
 const reset=()=>{after=null;previous=[];active='';};
 async function render(){
  if(!alive()||!ctx)return;
  const token=++load,choice=ctx.options.find(o=>o.key===active);
  E('master-results').replaceChildren();E('master-expenses').hidden=true;
  if(!choice){status.textContent='No eligible records for this selection.';expensePanel();return;}
  status.textContent='Calculating authorized report…';
  try{
   const got=await rpc('project_budget_master_report',{p_year:Number(year),p_month:month,p_kind:kind,p_selection:choice.key,p_company:choice.companyId||null,p_department:choice.departmentId||null,p_approved_only:approvedOnly,p_monthly:showMonthly});
   if(token!==load||!alive())return;
   if(!got?.model||!Array.isArray(got.model.unknown))throw Error('Incomplete server report. Refresh before reviewing totals.');
   const m={...got.model,key:choice.key,label:choice.label,costs:new Map(Object.entries(got.model.costs)),computed:new Map(Object.entries(got.model.computed)),extras:new Map(Object.entries(got.model.extras))};
   const coverage='Reports include only records authorized for this account. Project-level allocated administrative, financing and reserve rates are shown as memo outside project totals; standalone expenses are included only once.';
   E('master-results').innerHTML='<section class="panel"><p>'+coverage+'</p>'+table(['Selection','Budgets','Estimated included costs','Actual included costs','Known billing plan','Known billing actual','Reconciliation'],[[m.label,m.records,fmt(m.total.plan),fmt(m.total.actual),fmt(m.sales.plan),fmt(m.sales.actual),m.unknown.length?'Requires review':'No detected issue']])+'</section>'+detail(m,kind,deps,month);
   if(showMonthly){
    if(!Array.isArray(got.monthly)||got.monthly.length!==12)throw Error('Incomplete monthly server report. Refresh before reviewing totals.');
    const summary=document.createElement('section');summary.className='panel';summary.id='master-monthly-table';
    summary.innerHTML='<h3>Monthly comparison · '+esc(year)+'</h3><p class="muted">From the same authorized budgets and non-project expense schedule; dates govern billing, collections and costs. Undated receipts are excluded; unresolved references remain excluded as in the annual report.</p>'+table(['Month','Estimated costs','Actual costs','Cost variance','Planned billing','Actual billing','Expected collections','Actual collections',...(kind==='group'?['Internal excluded · estimate','Internal excluded · actual']:[])],got.monthly.map(r=>[r.month,fmt(r.costs.plan),fmt(r.costs.actual),fmt(r.costs.actual-r.costs.plan),fmt(r.billing.plan),fmt(r.billing.actual),fmt(r.collections.plan),fmt(r.collections.actual),...(kind==='group'?[fmt(r.internal.plan),fmt(r.internal.actual)]:[])]));
    E('master-results').prepend(summary);
   }
   status.textContent=(month?'Reporting month '+periodRange(year,month).from.slice(0,7)+'. ':'Reporting full year '+year+'. ')+(approvedOnly?'Approved project budgets only.':'Planning preview includes drafts; no approval is implied.')+' Non-project amounts are entered independently of project approvals. Financing through '+got.asOf+'.';
   expensePanel();
  }catch(e){if(token===load&&alive()){E('master-results').replaceChildren();status.textContent=e.message;expensePanel();}}
 }
 async function refresh(){
  const token=++load;ctx=null;status.textContent='Loading authorized report selections…';E('master-results').replaceChildren();E('master-expenses').hidden=true;
  try{
   const got=await rpc('project_budget_master_report_options',{p_year:Number(year),p_kind:kind,p_approved_only:approvedOnly,p_search:search,p_after:after,p_expense_after:expenseAfter});
   if(token!==load||!alive())return;
   if(!got||!['companies','departments','options','extras','allowedKinds'].every(k=>Array.isArray(got[k])))throw Error('Incomplete Master Budget selections.');
   const allowed=got.allowedKinds.filter(k=>allKinds.includes(k));
   if(!allowed.includes(kind)){kind=allowed[0]||'';if(kind){reset();return refresh();}}
   E('master-kind').innerHTML=allowed.map(k=>opt(k,names[k],kind)).join('');
   if(!kind){status.textContent='No Master Budget report permission for this account.';return;}
   ctx=got;
   if(!got.options.some(o=>o.key===active))active=got.options[0]?.key||'';
   E('master-selection').innerHTML=got.options.map(o=>opt(o.key,o.label,active)).join('');
   E('master-prev').disabled=!previous.length;E('master-next').disabled=!got.after;
   await render();
  }catch(e){if(token===load&&alive())status.textContent=e.message;}
 }
 function expensePanel(){
  const mgr=ctx.companies.filter(c=>c.canManage),p=E('master-expenses');
  p.hidden=kind==='project'||!mgr.length;
  if(p.hidden)return;
  p.innerHTML='<h3>Non-project operating &amp; common expense schedule</h3><p class="muted">Finance-only planning and actual reporting input. Do not enter an amount already recorded as a project cost. Choose a department for departmental costs or Company common for shared costs. Internal charges may be paired only between fully authorized companies. No ledger or bank transaction is created.</p><button id="master-add-expense">Add non-project amount</button><button id="master-expense-prev"'+(expensePrevious.length?'':' disabled')+'>Previous amounts</button><button id="master-expense-next"'+(ctx.expenseAfter?'':' disabled')+'>Next amounts</button><div id="master-expense-form"></div><div class="cost-scroll"><table class="register"><thead><tr><th>Company</th><th>Department</th><th>Month</th><th>Lane</th><th>Category</th><th>Reference</th><th>SAR</th><th>Direction</th><th>Action</th></tr></thead><tbody>'+ctx.extras.filter(e=>mgr.some(c=>id(c.id)===id(e.companyId))).map(e=>'<tr>'+[scopeCompany(ctx,e.companyId)?.name||'—',ctx.departments.find(d=>depKey(d.companyId,d.id)===depKey(e.companyId,e.departmentId))?.name||'Company common',e.month,e.lane,e.category,e.sourceRef,fmt(e.cents),e.direction+(e.internal?' · internal':'')].map(x=>'<td>'+esc(x)+'</td>').join('')+'<td><button data-master-expense-edit="'+esc(e.id)+'"'+(e.internal&&!e.counterpartyCompanyId?' disabled':'')+'>Edit</button></td></tr>').join('')+'</tbody></table></div>';
  E('master-add-expense').onclick=()=>form();E('master-expense-prev').onclick=()=>{expenseAfter=expensePrevious.pop()??null;refresh();};E('master-expense-next').onclick=()=>{expensePrevious.push(expenseAfter);expenseAfter=ctx.expenseAfter;refresh();};
  p.querySelectorAll('[data-master-expense-edit]').forEach(b=>b.onclick=()=>form(ctx.extras.find(x=>id(x.id)===b.dataset.masterExpenseEdit)));
  function form(row){
   const slot=E('master-expense-form');slot.innerHTML='<form class="erp-note"><div class="grid filter-grid"><label class="field">Company<select name="company"'+(row?' disabled':'')+'>'+mgr.map(x=>opt(id(x.id),x.name,id(row?.companyId))).join('')+'</select></label><label class="field">Department<select name="department"></select></label><label class="field">Month<input type="month" name="month" required min="'+year+'-01" max="'+year+'-12" value="'+esc(row?.month?.slice(0,7)||year+'-01')+'"></label><label class="field">Lane<select name="lane">'+opt('plan','Estimated',row?.lane||'plan')+opt('actual','Actual',row?.lane)+'</select></label><label class="field">Category<input name="category" required maxlength="150" value="'+esc(row?.category||'')+'"></label><label class="field">Unique reporting reference (source / schedule)<input name="source" required maxlength="150" value="'+esc(row?.sourceRef||'')+'"></label><label class="field">Amount SAR excl. VAT<input name="amount" required type="number" min="0" max="999999999999.99" step=".01" value="'+esc(row?Number(row.cents)/100:'')+'"></label><label class="field">Direction<select name="direction">'+opt('cost','Expense',row?.direction||'cost')+opt('income','Internal charge income only',row?.direction)+'</select></label><label class="field">Internal counterparty (optional)<select name="counterparty"></select></label><label class="field">Common matched internal reference<input name="internal" maxlength="150" value="'+esc(row?.internalReference||'')+'"></label></div><label><input name="noduplicate" type="checkbox" required> Confirm this amount is not already included in any project budget cost or billing.</label><div class="actions"><button class="primary">Save reporting amount</button><button type="button" id="master-expense-cancel">Cancel</button></div><p id="master-expense-status" role="status"></p></form>';
   const f=slot.querySelector('form'),fields=f.elements;
   function companyChange(){const c=fields.company.value;fields.department.innerHTML=opt('','Company common',id(row?.departmentId))+ctx.departments.filter(d=>id(d.companyId)===c).map(d=>opt(id(d.id),d.name,id(row?.departmentId))).join('');fields.counterparty.innerHTML=opt('','External / not internal',id(row?.counterpartyCompanyId))+mgr.filter(x=>id(x.id)!==c).map(x=>opt(id(x.id),x.name,id(row?.counterpartyCompanyId))).join('');}
   fields.company.onchange=companyChange;companyChange();E('master-expense-cancel').onclick=()=>slot.replaceChildren();
   f.onsubmit=async e=>{e.preventDefault();const out=E('master-expense-status'),send=f.querySelector('button.primary');
    if(!fields.counterparty.value&&(fields.direction.value==='income'||fields.internal.value.trim())||fields.counterparty.value&&!fields.internal.value.trim()){out.textContent='An internal charge requires both a counterparty company and common match reference.';return;}
    send.disabled=true;try{await rpc('project_budget_master_nonproject_save',{p_id:row?.id||null,p_version:row?.version||null,p_company:fields.company.value,p_department:fields.department.value||null,p_month:fields.month.value+'-01',p_lane:fields.lane.value,p_category:fields.category.value,p_source_ref:fields.source.value,p_amount:fields.amount.value,p_direction:fields.direction.value,p_counterparty:fields.counterparty.value||null,p_internal_ref:fields.internal.value||null});await refresh();}
    catch(err){if(out.isConnected)out.textContent=err.message;}finally{send.disabled=false;}
   };
  }
 }
 E('master-year').onchange=()=>{year=E('master-year').value;reset();expenseAfter=null;expensePrevious=[];refresh();};
 E('master-period').onchange=()=>{month=Number(E('master-period').value);render();};
 E('master-monthly-breakdown').onclick=()=>{showMonthly=!showMonthly;E('master-monthly-breakdown').setAttribute('aria-expanded',String(showMonthly));render();};
 E('master-kind').onchange=()=>{kind=E('master-kind').value;reset();refresh();};
 E('master-stage').onchange=()=>{approvedOnly=E('master-stage').value==='approved';reset();refresh();};
 E('master-selection').onchange=()=>{active=E('master-selection').value;render();};
 E('master-prev').onclick=()=>{after=previous.pop()??null;active='';refresh();};
 E('master-next').onclick=()=>{previous.push(after);after=ctx.after;active='';refresh();};
 let searchTimer;E('master-search').oninput=()=>{clearTimeout(searchTimer);searchTimer=setTimeout(()=>{if(!alive())return;search=E('master-search').value;reset();refresh();},250);};
 E('master-refresh').onclick=refresh;refresh();
}
const api={open,build,monthlyBreakdown,periodRange,matchingInternal,referenceFinancials};
if(typeof module!=='undefined'&&module.exports)module.exports=api;else root.ProjectMasterBudget=api;
})(globalThis);
