/* Project type-specific fields, phase register, and cash forecast. */
const LC=ProjectBudgetLifecycle;
function lifecycleField(key,title,type,value,scope='life'){
 return label(spec(key,title,type),value,'data-lifecycle="'+scope+'"').replace('data-key=', 'data-lifecycle-key=');
}
function lifecycleContractGroup(){
 const l=work.projectLifecycle,c=LC.typeConfig(work),C=ProjectBudgetCommercial,mixed=C.pricingMethod(work)==='Mixed';
 if(!c||!LC.enabled(work))return formGroup('Contract & delivery','<p class="muted">'+(!c?'Select a project type to define the contract.':'Enable phase-based budgeting to define contract delivery and acceptance terms.')+'</p>');
 const fl=(k,t,ty='text')=>lifecycleField(k,t,ty,l[k]);
 const pricing=work.boqPlan?'<p class="muted">Billing amounts are derived from approved BOQ components.</p>':!C.enabled(work)?'<p class="muted">Enable Commercial Terms to choose an invoice pricing method.</p>':work.type===LC.TYPES[0]?'<p class="muted">Invoice pricing: fixed monthly (lump sum per period), production quantity × tariff (unit rate), or both (mixed). Defined by Rental billing method above.</p>':fl('pricingMethod','Invoice pricing method',[...(!l.pricingMethod?[{value:'',label:'Existing amount / progress'}]:[]),...C.pricingMethods])+ (mixed?fl('fixedContractValue','Fixed lump sum component (SAR excl. VAT)','number'):'')+'<p class="muted">Lump Sum: contract amount × progress. Unit Rate: certified quantity × agreed rate. Mixed: fixed progress plus measured work. Billing schedule determines frequency, not pricing.</p>';
 return formGroup('Contract & delivery',pricing+lifecycleField('billingTiming','Billing schedule / timing',LC.billingTimings,LC.billingTiming(work))+fl('deliveryTerms','Delivery conditions')+fl('acceptanceCriteria','Acceptance criteria / certification'));
}
function lifecyclePanel(){
 const l=work.projectLifecycle,c=LC.typeConfig(work),locked=budgetEditorLocked()||page!=='plan';
 if(!c)return '<section class="panel"><h3>Project Definition</h3><p>Select a project type to view its requirements.</p></section>';
 if(!LC.enabled(work))return '<section class="panel"><h3>Project Definition</h3><p class="muted">Existing budgets retain their original cost and billing structure. '+(!locked?'You may enable the new phase-based definition for this draft. Existing lines will need a phase.':'')+'</p>'+(!locked?'<button type="button" id="enable-lifecycle">Enable phase-based budgeting</button>':'')+'</section>';
 const fl=(k,t,ty='text')=>lifecycleField(k,t,ty,l[k]),C=ProjectBudgetCommercial,measured=C.measured(work),mixed=C.pricingMethod(work)==='Mixed';


 const rental=()=>{
  const R=ProjectBudgetRental,p=work.rentalPlan||{};
  const fields=[['startMode','Execution path',R.starts],['setupStart','Foundation start','date'],['plannedStart','Rental / operation start','date'],['end','Contract / rental end','date'],['revenueMode','Rental billing method',R.modes],['fixed','Monthly fixed fee excl. VAT (SAR)','number'],['rate','Production tariff (SAR / unit)','number'],['forecast','Forecast production per month','number']];
  return formGroup('Setup and operation',fields.map(([k,t,ty])=>lifecycleField(k,t,ty,p[k],'rental')).join('')+fl('contractQuantity','Contracted production quantity','number')+fl('unit','Production unit'));
 };
 const extra=work.type===LC.TYPES[0]?rental():work.type===LC.TYPES[2]?formGroup('Supply definition',fl('mode','Supply route',['Local supply','Imported supply','Mixed supply'])+fl('scope','Goods / scope')+fl('contractQuantity','Contracted quantity (if applicable)','number')+fl('unit','Unit of measure')+fl('contractUnitPrice','Contract selling rate per unit (optional)','number')+fl('origin','Country / place of origin')+fl('incoterm','Incoterm / delivery responsibility')):work.type===LC.TYPES[3]?formGroup('Service definition',fl('mode','Service frequency',['One-time','Periodic'])+fl('frequency','Visit / maintenance frequency')+fl('serviceVisits','Contracted number of visits / periods (optional)','number')+fl('serviceRate','Selling fee per visit / period (optional)','number')+fl('scope','Service scope / service level')):'';
 const phaseContext=getPOPhaseContext(),executorChoices=(phaseContext?.departments||[]).map(d=>({value:String(d.id),label:d.name}));
 const phaseColumns=[['name','Phase name','text'],...(phaseContext?.configured?[['executorDepartmentId','Executing department',executorChoices]]:[]),...(work.type===LC.TYPES[1]?[['scope','Scope of work / construction package','text']]:[]),['kind','Phase type',c.kinds],['start','Planned start','date'],['end','Planned finish','date'],['deliverable','Deliverable / milestone','text'],...[['billingPct','Contract billing (%) — optional','number']],...(measured&&!(C.pricingMethod(work)==='Unit Rate'&&phaseContext?.matrix_configured)?[['invoiceQty','Planned billable quantity','number'],['invoiceUnit','Unit of measure','text'],['invoiceRate','Agreed selling rate (SAR / unit)','number']]:[]),['invoiceDate','Planned invoice date — optional','date']];
 const phaseRemove=(p,i)=>(page==='plan'&&!constructionMode()?'<button type="button" data-phase-cost="'+esc(p.code)+'" aria-label="Budget cost elements for '+esc(p.code)+'" '+(!phaseIsOwn(p)?'disabled title="This phase is assigned to another department"':'')+'>Budget Cost Elements</button> ':'')+(work.version&&window.ProjectBudgetBOQ?'<button type="button" data-phase-boq="'+esc(p.code)+'" aria-label="Work items for '+esc(p.code)+'">Phase Work Items</button> ':'')+'<button type="button" data-phase-remove="'+i+'" aria-label="Remove phase '+esc(p.code)+'" '+(locked||LC.inUse(work,p.code)?'disabled':'')+'>Remove</button>';
 const phaseFields=(p,i)=>'<article class="panel erp-form-group" style="margin:0"><div class="actions"><strong>'+esc(p.code)+'</strong>'+phaseRemove(p,i)+'</div>'+phaseColumns.map(([k,t,ty])=>lifecycleField(k,t,ty,k==='executorDepartmentId'?phaseExecutorOwner(p):p[k],'phase-'+i)).join('')+'</article>';
 const phaseTable=()=>{
  const headerTitles={name:'Phase name',scope:'Scope of work / construction package',kind:'Phase type',start:'Planned start',end:'Planned finish',deliverable:'Deliverable / milestone',billingPct:'Contract billing (%)',invoiceQty:'Billable quantity',invoiceUnit:'Unit',invoiceRate:'Selling rate (SAR / unit)',invoiceDate:'Invoice date (optional)'};
  const heads=phaseColumns.map(([k,t])=>'<th scope="col" data-col="'+esc(k)+'" title="'+esc(t)+'">'+esc(headerTitles[k]||t)+'</th>').join('');
  const rows=l.phases.map((p,i)=>'<tr><th scope="row">'+esc(p.code)+'</th>'+phaseColumns.map(([k,t,ty])=>'<td data-col="'+esc(k)+'">'+lifecycleField(k,t,ty,k==='executorDepartmentId'?phaseExecutorOwner(p):p[k],'phase-'+i).replace('<label class="field">'+t,'<label class="field"><span class="sr-only">'+esc(t)+' · '+esc(p.code)+'</span>').replace(k==='scope'?'<input type="text"':'__no_match__','<input type="text" maxlength="1000"')+'</td>').join('')+'<td>'+phaseRemove(p,i)+'</td></tr>').join('');
  return '<div class="cost-scroll erp-cost-grid" tabindex="0" aria-label="Construction execution phases"><table class="cost-entry" id="construction-phase-table"><thead><tr><th scope="col">Phase code</th>'+heads+'<th scope="col">Action</th></tr></thead><tbody>'+(rows||'<tr><td colspan="'+(phaseColumns.length+2)+'" class="muted">No phases yet. Add a phase or suggest phases for this type.</td></tr>')+'</tbody></table></div>';
 };
 const priorScope=work.type===LC.TYPES[1]&&String(l.scope||'').trim()?'<p class="muted" id="legacy-scope-reference"><strong>Previously recorded overall scope (reference):</strong> '+esc(l.scope)+'</p>':'';
 const phaseRegister=work.type===LC.TYPES[1]?priorScope+phaseTable():'<div class="grid">'+l.phases.map(phaseFields).join('')+'</div>';
 return '<section id="lifecycle-definition" class="panel erp-information"><h2>Project Definition · '+esc(work.type)+'</h2><p class="muted">'+esc(c.help)+'</p>'+(extra?formGroups([extra]):'')+
 '<h3>Execution Phases</h3><p class="muted">Use stable phase codes on costs, invoices and payment schedules. Define a separate phase for every work package or recurring service period you want to measure. Planned and actual cost dates remain independent.</p>'+(C.pricingMethod(work)==='Unit Rate'&&phaseContext?.matrix_configured?'<p class="muted">Item quantities and unit prices are maintained in Contract Quantities below Budget Information.</p>':'')+'<div class="actions">'+(!locked?'<button type="button" id="phase-add">Add phase</button><button type="button" id="phase-suggest" '+(l.phases.length?'disabled':'')+'>Suggest phases for this type</button>':'')+'</div>'+(phaseContext?.configured&&!phaseContext.is_primary&&!locked&&!l.phases.length?'<button type="button" id="use-assigned-po-phases">Use assigned PO phases</button>':'')+phaseRegister+'<p id="lifecycle-status" role="status" class="muted"></p></section>';
}
function bindLifecycle(){
 const host=E('lifecycle-definition'),fields=E('workspace');E('enable-lifecycle')?.addEventListener('click',()=>{work.projectLifecycle=LC.create(work);render();});
 E('use-assigned-po-phases')?.addEventListener('click',installAssignedPOPhases);
 host?.querySelectorAll('[data-lifecycle-key="executorDepartmentId"]').forEach(el=>{if(!getPOPhaseContext()?.is_primary||budgetEditorLocked())el.disabled=true;});
 host?.querySelectorAll('[data-phase-cost]').forEach(b=>b.onclick=()=>openPhaseCostElements(b.dataset.phaseCost));
 host?.querySelectorAll('[data-phase-boq]').forEach(b=>b.onclick=()=>openBudgetBOQ(b.dataset.phaseBoq));
 if(!LC.enabled(work)||budgetEditorLocked()||page!=='plan')return;
 const l=work.projectLifecycle,C=ProjectBudgetCommercial;
 const sync=()=>{
  const show=(scope,key,ok)=>{const f=host?.querySelector('[data-lifecycle="'+scope+'"][data-lifecycle-key="'+key+'"]');if(f)f.closest('label').hidden=!ok;};
  if(work.type===LC.TYPES[0]){
   const p=work.rentalPlan||{};
   show('rental','setupStart',p.startMode==='Set up then operate');show('rental','fixed',p.revenueMode!=='Production quantity');show('rental','rate',p.revenueMode!=='Fixed monthly');show('rental','forecast',p.revenueMode!=='Fixed monthly');show('life','contractQuantity',p.revenueMode!=='Fixed monthly');show('life','unit',p.revenueMode!=='Fixed monthly');
  }
  if(work.type===LC.TYPES[2]){show('life','origin',l.mode!=='Local supply');show('life','incoterm',l.mode!=='Local supply');}
  if(work.type===LC.TYPES[3]){show('life','frequency',l.mode==='Periodic');show('life','serviceVisits',l.mode==='Periodic');show('life','serviceRate',l.mode==='Periodic');}
 };
 fields.querySelectorAll('[data-lifecycle]').forEach(el=>{el.oninput=()=>{
  const scope=el.dataset.lifecycle,k=el.dataset.lifecycleKey;
  if(scope==='life'){
   if(k==='pricingMethod'){
    const prev=l.pricingMethod||'';
    if(prev===el.value)return;
    if(!mayLeavePOQuantityScreen()){el.value=prev;return;}
    if(!C.pricingMethods.includes(el.value)){el.value=prev;return;}
    if(['plan','actual'].some(lane=>(work.data?.[lane]?.billing||[]).some(r=>['Invoice','Issued invoice'].includes(r.kind)))){
     el.value=prev;(E('lifecycle-status')||E('save-status')).textContent='Reconcile existing regular invoices before changing the pricing method.';return;
    }
    if(l.phases.some(p=>p.invoiceQty||p.invoiceRate||p.invoiceUnit)&&!confirm('Change the invoice pricing method and clear incompatible phase measurement inputs? Phase percentages, dates and costs remain.')){el.value=prev;return;}
    l.pricingMethod=el.value;delete l.fixedContractValue;
    if(['Fixed lump sum','Mixed'].includes(l.billingModel))l.billingModel=LC.typeConfig(work).billing[0];
    for(const p of l.phases)for(const k of ['invoiceQty','invoiceRate','invoiceUnit'])delete p[k];
    render();return;
   }
   if(k==='billingTiming'){if(!LC.billingTimings.includes(el.value)){el.value=LC.billingTiming(work);return;}l.billingTiming=el.value;const hint=E('billing-schedule-label');if(hint)hint.textContent=el.value;return;}
   l[k]=el.value;
  }
  else if(scope==='rental'){work.rentalPlan??={days:'0'};work.rentalPlan[k]=el.value;if(k==='startMode'&&el.value==='Operate from start')delete work.rentalPlan.setupStart;if(k==='revenueMode'){l.billingModel=({'Fixed monthly':'Monthly rental','Production quantity':'Production quantity','Fixed + production':'Fixed + production'})[el.value]||l.billingModel;const m=fields.querySelector('[data-lifecycle-key="billingModel"]');if(m)m.value=l.billingModel;}}
  else {l.phases[Number(scope.slice(6))][k]=el.value;if(k==='executorDepartmentId'){render();return;}}
  sync();
 };});
 E('phase-add')?.addEventListener('click',()=>{try{LC.addPhase(work);render();}catch(e){E('lifecycle-status').textContent=e.message;}});
 E('phase-suggest')?.addEventListener('click',()=>{try{LC.suggest(work);render();}catch(e){E('lifecycle-status').textContent=e.message;}});
 host?.querySelectorAll('[data-phase-remove]').forEach(b=>b.onclick=()=>{const p=l.phases[+b.dataset.phaseRemove];if(p&&!budgetEditorLocked()&&!LC.inUse(work,p.code)&&confirm('Remove unused phase '+p.code+'?')&&LC.removePhase(work,p.code))render();});
 sync();
}
function lifecycleInvoicePanel(){
 if(page!=='plan'||!LC.enabled(work)||work.type===LC.TYPES[0]||work.boqPlan)return '';
 return '<section class="panel"><h3>Billing by execution phase</h3><p class="muted">Generate regular planned invoices from the phase pricing inputs (progress, measured quantities, or both). Their collection and retention dates follow Commercial Terms. Existing manual and actual invoices are not replaced.</p><button type="button" id="generate-phase-invoices">Generate phase forecast</button><p id="phase-invoice-status" role="status"></p></section>';
}
function bindLifecycleInvoices(){
 E('generate-phase-invoices')?.addEventListener('click',()=>{
  const msg=E('phase-invoice-status');try{
   const rows=LC.billingRows(work,primaryRef(work)||work.ref),existing=work.data.plan.billing||[],manual=existing.filter(r=>r.kind==='Invoice'&&!r.phaseForecast);
   if(manual.some(r=>rows.some(x=>norm(r.invoice)===norm(x.invoice)||r.phaseId===x.phaseId)))throw Error('A manual invoice already covers a generated phase. Reconcile it before generating.');
   if(existing.some(r=>r.phaseForecast)&&!confirm('Replace the generated phase forecast? Manual and actual invoices remain unchanged.'))return;
   if([...manual,...rows].reduce((sum,r)=>sum+grossC(r),0)>money(Number(work.projectValueBeforeVat)))throw Error('The planned total exceeds the allocated contract value.');
   installTerms([...manual,...rows]);E('phase-invoice-status').textContent='Forecast generated. Save to keep it.';
  }catch(e){msg.textContent=e.message;}
 });
}
function lifecyclePaymentsPanel(){
 const locked=budgetEditorLocked(),planned=page==='plan',rows=planned?work.projectLifecycle.payments||[]:work.projectLifecycleActual?.payments||[],progress=work.projectLifecycleActual?.progress||{};
 const status=planned?'':'<section class="panel"><h2>Actual phase progress</h2><p class="muted">Record actual dates and physical completion, independently of billing and cost.</p><div class="grid">'+LC.phaseRows(work).map(p=>'<article class="erp-form-group"><strong>'+esc(p.code+' · '+p.name)+'</strong><p class="muted">'+esc((p.start||'—')+' → '+(p.end||'—'))+'</p>'+[['start','Actual start','date'],['end','Actual completion','date'],['percent','Physical completion (%)','number']].map(([k,t,ty])=>lifecycleField(k,t,ty,progress[p.code]?.[k]??'','progress-'+p.code)).join('')+'</article>').join('')+'</div></section>';
 return status+'<section class="panel"><h2>'+(planned?'Planned supplier / project payments':'Actual cash payments')+'</h2><p class="muted">'+(planned?'Record planned cash outflows by phase, including deposits and installments. This is independent of accounting cost and depreciation. No bank payment is created.':'Record only confirmed cash outflows; keep the external ERP / bank reference. This does not execute a bank payment or add an actual cost. Do not enter the same payment twice.')+'</p><div class="actions"><button id="phase-payment-add" type="button" '+(locked?'disabled':'')+'>Add payment</button></div>'+
 (rows.length?'<div class="grid">'+rows.map((r,i)=>'<article class="erp-form-group"><strong>Payment '+(i+1)+'</strong>'+[['ref','Payment reference','text'],['phaseId','Execution phase',LC.choices(work)],['date',planned?'Expected payment date':'Actual payment date','date'],['amount','Amount excluding VAT (SAR)','number'],['description','Description','text']].map(([k,t,ty])=>lifecycleField(k,t,ty,r[k],'pay-'+i)).join('')+'<button type="button" data-phase-payment-remove="'+i+'" '+(locked?'disabled':'')+'>Remove</button></article>').join('')+'</div>':'<p>No payments entered.</p>')+'</section>';
}
function bindLifecyclePayments(){
 const owner=()=>page==='plan'?work.projectLifecycle:(work.projectLifecycleActual??={payments:[],progress:{}});
 if(budgetEditorLocked())return;
 E('phase-payment-add')?.addEventListener('click',()=>{const state=owner();state.payments??=[];if(state.payments.length<500){state.payments.push({ref:'',phaseId:LC.phaseRows(work).length===1?LC.phaseRows(work)[0].code:'',date:'',amount:'',description:''});render();}});
 E('workspace').querySelectorAll('[data-lifecycle^="pay-"]').forEach(el=>el.oninput=()=>owner().payments[Number(el.dataset.lifecycle.slice(4))][el.dataset.lifecycleKey]=el.value);
 E('workspace').querySelectorAll('[data-lifecycle^="progress-"]').forEach(el=>el.oninput=()=>{const state=owner();state.progress??={};const id=el.dataset.lifecycle.slice(9);(state.progress[id]??={})[el.dataset.lifecycleKey]=el.value;});
 E('workspace').querySelectorAll('[data-phase-payment-remove]').forEach(b=>b.onclick=()=>{owner().payments.splice(+b.dataset.phasePaymentRemove,1);render();});
}
function lifecycleReport(o){
 if(!LC.enabled(o))return '';
 const buckets=new Map(LC.phaseRows(o).map(p=>[p.code,{p,planned:0,actual:0,invoicePlan:0,invoiceActual:0,expected:0,receipts:0,cashPlan:0,cashActual:0}]));
 buckets.set('',{p:{name:'Contract-level / unassigned',code:'—'},planned:0,actual:0,invoicePlan:0,invoiceActual:0,expected:0,receipts:0,cashPlan:0,cashActual:0});
 const get=id=>buckets.get(id)||buckets.get('');
 for(const lane of ['plan','actual'])for(const x of costLines(o,lane).lines){
  const id=x.r.phaseId||(Object.hasOwn(overheadGroups,x.key)?'':'');get(id)[lane==='plan'?'planned':'actual']+=x.cents;
 }
 const plan=o.data.plan.billing||[],actual=o.data.actual.billing||[],legacyRetention=plan.some(r=>r.kind==='Retention release');
 for(const r of plan){const b=get(r.phaseId);if(r.kind==='Invoice'&&r.invoiceInputMode==='PO Details'&&r.phaseAmounts){let prior=0,allocated=0,total=grossC(r),expected=Math.max(0,total-holdC(r)-money(n(r.advance)))+(legacyRetention?0:holdC(r));for(const code of r.phaseIds||Object.keys(r.phaseAmounts)){const v=money(n(r.phaseAmounts[code]));prior+=v;const next=total?Math.round(expected*prior/total):0;get(code).invoicePlan+=v;get(code).expected+=next-allocated;allocated=next;}continue;}if(r.kind==='Invoice'){b.invoicePlan+=grossC(r);b.expected+=Math.max(0,grossC(r)-holdC(r)-money(n(r.advance)))+(legacyRetention?0:holdC(r));}else if(r.kind===PLAN_ADV||r.kind==='Retention release')b.expected+=grossC(r);}
 for(const r of actual){if(r.kind===REG)get(r.phaseId).invoiceActual+=grossC(r);if(isCash(r)){const inv=actual.find(x=>isIssued(x)&&norm(x.invoice)===norm(r.link));get(inv?.phaseId).receipts+=grossC(r);}}
 for(const r of o.projectLifecycle.payments||[])get(r.phaseId).cashPlan+=money(n(r.amount));
 for(const r of o.projectLifecycleActual?.payments||[])get(r.phaseId).cashActual+=money(n(r.amount));
 for(const r of o.rentalActual?.payments||[])get('').cashActual+=money(n(r.amount));
 const data=[...buckets.values()],sum=k=>data.reduce((a,x)=>a+x[k],0),s=x=>sar(x/100);
 const totals=['TOTAL','','',s(sum('planned')),s(sum('actual')),s(sum('actual')-sum('planned')),s(sum('invoicePlan')),s(sum('invoiceActual')),s(sum('expected')),s(sum('receipts')),s(sum('cashPlan')),s(sum('cashActual'))];
 const rows=data.map(x=>{const a=o.projectLifecycleActual?.progress?.[x.p.code],status=a?.end?'Completed '+a.end+(x.p.end&&a.end>x.p.end?' · Late':''):a?.percent!==undefined&&a.percent!==''?a.percent+'% · '+(a.start||'Not started')+(x.p.end&&new Date().toISOString().slice(0,10)>x.p.end&&Number(a.percent)<100?' · Overdue':''):'Not recorded';return [x.p.code+' · '+x.p.name,[x.p.start,x.p.end].filter(Boolean).join(' → ')||'—',status,s(x.planned),s(x.actual),s(x.actual-x.planned),s(x.invoicePlan),s(x.invoiceActual),s(x.expected),s(x.receipts),s(x.cashPlan),s(x.cashActual)];});
 const percent=sum('planned')?((sum('actual')/sum('planned'))*100).toFixed(1)+'%':'—';
 const due=[],paid=[],collect=[],received=[];
 for(const r of o.projectLifecycle.payments||[])due.push({date:r.date,cents:money(n(r.amount))});
 for(const r of o.projectLifecycleActual?.payments||[])paid.push({date:r.date,cents:money(n(r.amount))});
 for(const r of o.rentalActual?.payments||[])paid.push({date:r.date,cents:money(n(r.amount))});
 for(const r of plan){if(r.kind==='Invoice'){const d=plannedDate(r);if(d)collect.push({date:d,cents:Math.max(0,grossC(r)-holdC(r)-money(n(r.advance)))});if(!legacyRetention&&r.retentionDue)collect.push({date:r.retentionDue,cents:holdC(r)});}else if((r.kind===PLAN_ADV||r.kind==='Retention release')&&plannedDate(r))collect.push({date:plannedDate(r),cents:grossC(r)});}
 for(const r of actual.filter(isCash))received.push({date:r.date,cents:grossC(r)});
 const series=ProjectBudgetRental.cashSeries({plannedCosts:due,actualPayments:paid,expected:collect,receipts:received});
 const cashRows=series.rows.map(r=>[r.m,s(r.expected),s(r.plannedCosts),s(r.plan),s(r.receipts),s(r.actualPayments),r.actual==null?'—':s(r.actual)]);
 return '<section class="panel"><h2>Project Execution &amp; Cost Control</h2><p class="muted">Full project period (independent of date filters). Phase-level plan vs actual. Positive cost variance is unfavorable; actual cash payments are separate from actual cost. Amounts exclude VAT. Overhead allocations and advance receipts not assigned to a phase remain contract-level.</p><div class="grid kpis">'+kv('Planned costs',sum('planned'))+kv('Actual costs',sum('actual'))+kv('Cost variance',sum('actual')-sum('planned'))+'<div class="kpi"><span>Cost consumed</span><strong>'+percent+'</strong></div></div>'+table(['Execution phase','Planned dates','Actual progress','Estimated cost','Actual cost','Cost variance','Planned billing','Actual billing','Expected collections','Actual collections','Planned cash outflow','Actual cash outflow'],[...rows,totals])+
 '<h3>Cash flow by month</h3><p class="muted">Forecast uses only explicitly scheduled payments and dated collections. An empty payment schedule is not a zero-cost or fully funded project. Actual balances use recorded receipts and payments only.</p>'+(due.length&&collect.length?'<p>Indicative month-end funding gap (scheduled items only): <strong>'+s(series.gap||0)+'</strong></p>':'<p class="muted">Funding gap unavailable until payment and receipt dates are entered.</p>')+(cashRows.length?table(['Month','Planned receipts','Planned payments','Planned cumulative','Actual receipts','Actual payments','Actual cumulative'],cashRows):'<p class="muted">No dated cash movements yet.</p>')+'</section>';
}

function lifecyclePortfolio(){
 const host=E('workspace');host.innerHTML='<section class="panel"><h2>Project Type &amp; Phase Portfolio</h2><p class="muted">Authorized companies; full project periods. Direct accounting costs exclude general allocations. Planned and actual cash payments are independent. Use Master Budget for consolidated sales and group-level eliminations.</p><label class="field">Budget scope<select id="phase-portfolio-scope"><option value="approved">Approved only</option><option value="all">All stages — comparison only</option></select></label><button type="button" id="phase-portfolio-refresh">Refresh</button><div id="phase-portfolio-result" aria-live="polite"></div></section>';
 const scope=E('phase-portfolio-scope'),out=E('phase-portfolio-result');let token=0;
 const load=async()=>{const t=++token;out.textContent='Calculating authorized phase totals…';try{const r=await liveRpc('project_budget_phase_portfolio',{p_approved_only:scope.value==='approved'});if(t!==token||!out.isConnected)return;if(!Array.isArray(r?.rows))throw Error('Could not verify the phase portfolio.');const s=x=>sar(Number(x)/100);out.innerHTML='<p>'+esc(r.budget_count)+' phase-based budgets</p>'+table(['Company','Project type','Phase type','Phases','Started','Completed','Estimated direct cost','Actual direct cost','Cost variance','Planned cash payments','Actual cash payments'],r.rows.map(x=>[x.company,x.project_type,x.phase_kind,x.phases,x.started,x.completed,s(x.estimated),s(x.actual),s(Number(x.actual)-Number(x.estimated)),s(x.planned_payments),s(x.actual_payments)]));}catch(e){if(t===token&&out.isConnected)out.textContent=e.message;}};
 scope.onchange=load;E('phase-portfolio-refresh').onclick=load;load();
}
