/* Type-specific contract fields and independent payment schedules. */
const LC=ProjectBudgetLifecycle;
function lifecycleField(key,title,type,value,scope='life'){
 return label(spec(key,title,type),value,'data-lifecycle="'+scope+'"').replace('data-key=', 'data-lifecycle-key=');
}
function lifecycleContractGroup(){
 const l=work.projectLifecycle,c=LC.typeConfig(work),C=ProjectBudgetCommercial,mixed=C.pricingMethod(work)==='Mixed';
 if(!c||!LC.enabled(work))return formGroup('Contract & delivery','<p class="muted">'+(!c?'Select a project type to define the contract.':'Save or define the project contract to enter delivery and acceptance terms.')+'</p>');
 const fl=(k,t,ty='text')=>lifecycleField(k,t,ty,l[k]);
 const pricing=!C.enabled(work)?'<p class="muted">Enable Commercial Terms to choose an invoice pricing method.</p>':work.type===LC.TYPES[0]?'<p class="muted">Invoice pricing: fixed monthly (lump sum per period), production quantity × tariff (unit rate), or both (mixed). Defined by Rental billing method above.</p>':fl('pricingMethod','Invoice pricing method',[...(!l.pricingMethod?[{value:'',label:'Existing amount / progress'}]:[]),...C.pricingMethods])+ (mixed?fl('fixedContractValue','Fixed lump sum component (SAR excl. VAT)','number'):'')+'<p class="muted">Lump Sum: contract amount × progress. Unit Rate: certified quantity × agreed rate. Mixed: fixed progress plus measured work. Billing schedule determines frequency, not pricing.</p>';
 return formGroup('Contract & delivery',pricing+lifecycleField('billingTiming','Billing schedule / timing',LC.billingTimings,LC.billingTiming(work))+fl('deliveryTerms','Delivery conditions')+fl('acceptanceCriteria','Acceptance criteria / certification')+fl('scope','Scope of work / goods / services')+projectTypeFields());
}
function projectTypeFields(){
 const l=work.projectLifecycle;
 const fl=(k,t,ty='text')=>lifecycleField(k,t,ty,l[k]);
 if(work.type===LC.TYPES[0]){
  const R=ProjectBudgetRental,p=work.rentalPlan||{};
  return [['startMode','Execution path',R.starts],['setupStart','Foundation start','date'],['plannedStart','Rental / operation start','date'],['end','Contract / rental end','date'],['revenueMode','Rental billing method',R.modes],['fixed','Monthly fixed fee excl. VAT (SAR)','number'],['rate','Production tariff (SAR / unit)','number'],['forecast','Forecast production per month','number']].map(([k,t,ty])=>lifecycleField(k,t,ty,p[k],'rental')).join('')+fl('contractQuantity','Contracted production quantity','number')+fl('unit','Production unit');
 }
 if(work.type===LC.TYPES[2])return fl('mode','Supply route',['Local supply','Imported supply','Mixed supply'])+fl('contractQuantity','Contracted quantity (if applicable)','number')+fl('unit','Unit of measure')+fl('contractUnitPrice','Contract selling rate per unit (optional)','number')+fl('origin','Country / place of origin')+fl('incoterm','Incoterm / delivery responsibility');
 if(work.type===LC.TYPES[3])return fl('mode','Service pattern',['One-time','Periodic'])+fl('frequency','Service frequency')+fl('serviceVisits','Estimated visits','number')+fl('serviceRate','Service rate (SAR)','number');
 return '';
}
function bindLifecycle(){
 const host=E('workspace'),fields=host;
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

    if(!C.pricingMethods.includes(el.value)){el.value=prev;return;}
    if(['plan','actual'].some(lane=>(work.data?.[lane]?.billing||[]).some(r=>['Invoice','Issued invoice'].includes(r.kind)))){
     el.value=prev;(E('lifecycle-status')||E('save-status')).textContent='Reconcile existing regular invoices before changing the pricing method.';return;
    }
    l.pricingMethod=el.value;delete l.fixedContractValue;
    if(['Fixed lump sum','Mixed'].includes(l.billingModel))l.billingModel=LC.typeConfig(work).billing[0];
    render();return;
   }
   if(k==='billingTiming'){if(!LC.billingTimings.includes(el.value)){el.value=LC.billingTiming(work);return;}l.billingTiming=el.value;const hint=E('billing-schedule-label');if(hint)hint.textContent=el.value;return;}
   l[k]=el.value;
  }
  else if(scope==='rental'){work.rentalPlan??={days:'0'};work.rentalPlan[k]=el.value;if(k==='startMode'&&el.value==='Operate from start')delete work.rentalPlan.setupStart;if(k==='revenueMode'){l.billingModel=({'Fixed monthly':'Monthly rental','Production quantity':'Production quantity','Fixed + production':'Fixed + production'})[el.value]||l.billingModel;const m=fields.querySelector('[data-lifecycle-key="billingModel"]');if(m)m.value=l.billingModel;}}
  sync();
 };});
 sync();
}
function lifecyclePaymentsPanel(){
 const locked=budgetEditorLocked(),planned=page==='plan',rows=planned?work.projectLifecycle.payments||[]:work.projectLifecycleActual?.payments||[];
 return '<section class="panel"><h2>'+(planned?'Planned supplier / project payments':'Actual cash payments')+'</h2><p class="muted">Cash payments are independent of accounting costs and depreciation. No bank payment is executed.</p><button type="button" id="project-payment-add" '+(locked?'disabled':'')+'>Add payment</button>'+
 (rows.length?'<div class="grid">'+rows.map((r,i)=>'<article class="erp-form-group"><strong>Payment '+(i+1)+'</strong>'+[['ref','Payment reference','text'],['date',planned?'Expected payment date':'Actual payment date','date'],['amount','Amount excluding VAT (SAR)','number'],['description','Description','text']].map(([k,t,ty])=>lifecycleField(k,t,ty,r[k],'pay-'+i)).join('')+'<button type="button" data-payment-remove="'+i+'" '+(locked?'disabled':'')+'>Remove</button></article>').join('')+'</div>':'<p>No payments recorded.</p>')+'</section>';
}
function bindLifecyclePayments(){
 const owner=()=>page==='plan'?work.projectLifecycle:(work.projectLifecycleActual??={payments:[]});
 if(budgetEditorLocked())return;
 E('project-payment-add')?.addEventListener('click',()=>{const state=owner();state.payments??=[];if(state.payments.length<500){state.payments.push({ref:'',date:'',amount:'',description:''});render();}});
 E('workspace').querySelectorAll('[data-lifecycle^="pay-"]').forEach(el=>el.oninput=()=>owner().payments[Number(el.dataset.lifecycle.slice(4))][el.dataset.lifecycleKey]=el.value);
 E('workspace').querySelectorAll('[data-payment-remove]').forEach(b=>b.onclick=()=>{owner().payments.splice(+b.dataset.paymentRemove,1);render();});
}
function lifecycleReport(o){
 if(!LC.enabled(o))return '';const plan=o.data.plan.billing||[],actual=o.data.actual.billing||[],legacyRetention=plan.some(r=>r.kind==='Retention release'),s=x=>sar(x/100);
 const due=[],paid=[],collect=[],received=[];
 for(const r of o.projectLifecycle.payments||[])due.push({date:r.date,cents:money(n(r.amount))});
 for(const r of o.projectLifecycleActual?.payments||[])paid.push({date:r.date,cents:money(n(r.amount))});
 for(const r of o.rentalActual?.payments||[])paid.push({date:r.date,cents:money(n(r.amount))});
 for(const r of plan){if(r.kind==='Invoice'){const d=plannedDate(r);if(d)collect.push({date:d,cents:Math.max(0,grossC(r)-holdC(r)-money(n(r.advance)))});if(!legacyRetention&&r.retentionDue)collect.push({date:r.retentionDue,cents:holdC(r)});}else if((r.kind===PLAN_ADV||r.kind==='Retention release')&&plannedDate(r))collect.push({date:plannedDate(r),cents:grossC(r)});}
 for(const r of actual.filter(isCash))received.push({date:r.date,cents:grossC(r)});
 const series=ProjectBudgetRental.cashSeries({plannedCosts:due,actualPayments:paid,expected:collect,receipts:received});
 const cashRows=series.rows.map(r=>[r.m,s(r.expected),s(r.plannedCosts),s(r.plan),s(r.receipts),s(r.actualPayments),r.actual==null?'—':s(r.actual)]);

 return '<section class="panel"><h2>Scheduled project cash flow</h2><p class="muted">Forecast uses explicitly scheduled payments and dated collections. Actual payments remain separate from costs. Amounts exclude VAT.</p>'+(due.length&&collect.length?'<p>Indicative month-end funding gap (scheduled items only): <strong>'+s(series.gap||0)+'</strong></p>':'<p class="muted">Funding gap unavailable until payment and receipt dates are entered.</p>')+(cashRows.length?table(['Month','Expected collections','Planned payments','Planned cash balance','Actual collections','Actual payments','Actual cash balance'],cashRows):'')+'</section>';
}
