/* Versioned, optional project phase model. Existing budgets keep their original behaviour. */
(function(root){
 'use strict';
 const TYPES=['Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services'];
 const configs=[
  {kinds:['Foundation / construction','Operating','Handover'],suggest:[['Engineering & mobilization','Foundation / construction'],['Construction & installation','Foundation / construction'],['Commissioning & acceptance','Foundation / construction'],['Operation / rental','Operating'],['Final handover','Handover']],billing:['Monthly rental','Production quantity','Fixed + production','Milestone / mixed'],help:'Define setup work packages, commissioning, operating period and delivery. The rental contract values below feed the existing rental forecast.'},
  {kinds:['Construction / fabrication','Testing / acceptance','Handover'],suggest:[['Engineering & mobilization','Construction / fabrication'],['Fabrication / construction','Construction / fabrication'],['Installation & testing','Testing / acceptance'],['Final delivery','Handover']],billing:['Milestones','Progress billing','Fixed lump sum','Mixed'],help:'Define work packages and acceptance milestones. Costs are assigned to their executing phase; invoice percentages are optional planning inputs.'},
  {kinds:['Procurement','Logistics / import','Delivery / acceptance'],suggest:[['Purchase / manufacture','Procurement'],['Transport / clearance','Logistics / import'],['Delivery & acceptance','Delivery / acceptance']],billing:['Delivery batches','Single delivery','Milestones','Mixed'],help:'Define the procurement, shipment and delivery batches. Only use import-related fields when supply includes imports.'},
  {kinds:['Mobilization','One-time service','Recurring service','Acceptance'],suggest:[['Mobilization','Mobilization'],['Service execution','One-time service'],['Acceptance','Acceptance']],billing:['One-time service','Recurring service','Milestones','Mixed'],help:'Choose one-time or periodic services, define visits or service periods, and enter acceptance requirements.'}
 ];
 const typeConfig=o=>configs[TYPES.indexOf(o.type)];
 const billingTimings=['Monthly / Periodic','Milestone / Progress'];
 const billingTiming=o=>billingTimings.includes(o?.projectLifecycle?.billingTiming)?o.projectLifecycle.billingTiming:((o?.type===TYPES[0]&&!['Milestone / mixed'].includes(o?.projectLifecycle?.billingModel))||o?.projectLifecycle?.billingModel==='Recurring service'||o?.type===TYPES[3]&&o?.projectLifecycle?.mode==='Periodic'?billingTimings[0]:billingTimings[1]);
 const enabled=o=>o?.projectLifecycle?.version===1;
 const phaseRows=o=>enabled(o)?o.projectLifecycle.phases||[]:[];
 const codeFormat=/^P[0-9]{3}$/;
 const validDate=v=>typeof v==='string'&&/^\d{4}-\d{2}-\d{2}$/.test(v)&&v>='1900-01-01'&&v<='2199-12-31'&&Number.isFinite(Date.parse(v))&&new Date(v).toISOString().slice(0,10)===v;
 const txt=v=>typeof v==='string'?v.trim():'';
 const amount=v=>v!==''&&v!=null&&/^\d+(?:\.\d+)?$/.test(String(v))&&Number.isFinite(Number(v))&&Number(v)<=1e12;
 const percent=v=>v===''||v==null||amount(v)&&Number(v)<=100;
 const phase=(o,id)=>phaseRows(o).find(x=>x.code===id);
 const choices=o=>phaseRows(o).map(p=>({value:p.code,label:p.code+' · '+p.name}));
 function create(o){
  const c=typeConfig(o);if(!c)throw Error('Select a project type first.');
  return {version:1,type:o.type,billingTiming:o.type===TYPES[0]?billingTimings[0]:billingTimings[1],...(o.type!==TYPES[0]&&root.ProjectBudgetCommercial?.enabled(o)&&!['plan','actual'].some(lane=>(o.data?.[lane]?.billing||[]).some(r=>['Invoice','Issued invoice'].includes(r.kind)))?{pricingMethod:'Lump Sum',fixedContractValue:''}:{}),mode:TYPES[2]===o.type?'Local supply':TYPES[3]===o.type?'One-time':'',billingModel:o.type===TYPES[0]?({'Fixed monthly':'Monthly rental','Production quantity':'Production quantity','Fixed + production':'Fixed + production'})[o.rentalPlan?.revenueMode]||c.billing[0]:c.billing[0],retentionEnabled:Number(o.retentionPct||0)>0?'Yes':'No',deliveryTerms:'',acceptanceCriteria:'',incoterm:'',origin:'',contractQuantity:'',unit:'',contractUnitPrice:'',frequency:'',serviceVisits:'',serviceRate:'',scope:'',phases:[],nextPhase:1,payments:[]};
 }
 function populated(o){return ['plan','actual'].some(l=>Object.values(o.data?.[l]||{}).some(r=>Array.isArray(r)&&r.length));}
 function resetType(o,next){
  if(next===o.type)return false;
  if(!TYPES.includes(next))throw Error('Choose a project type.');
  // Phase definitions are draft configuration, not financial transactions.
  // Never reuse old phase codes for a different type when entries already depend on them.
  const actual=o.projectLifecycleActual;
  if(populated(o)||o.constructionPurchases?.length||o.projectLifecycle?.payments?.length||actual?.payments?.length||Object.keys(actual?.progress||{}).length||o.rentalActual)throw Error('This budget contains cost, billing, payment or progress entries. Reconcile those entries before changing the project type.');
  const nextDefinition=create({...o,type:next,rentalPlan:undefined});
  delete o.rentalPlan;
  o.type=next;o.projectCategory=next;o.projectLifecycle=nextDefinition;delete o.constructionBudgetVersion;delete o.constructionPurchases;delete o.constructionPricingReference;if(next===TYPES[1])o.constructionBudgetVersion=1;
  return true;
 }
 function addPhase(o,kind='',name=''){
  const l=o.projectLifecycle,c=typeConfig(o);if(!l||!c||l.phases.length>=50)throw Error('Up to 50 project phases are supported.');
  if(!l.phases.length){if(anyPhaseReference(o))throw Error('Reconcile linked phase entries before starting a new phase sequence.');l.nextPhase=1;}
  if(l.nextPhase>999)throw Error('Up to 999 phase codes are supported.');
  const code='P'+String(l.nextPhase++).padStart(3,'0');
  l.phases.push({code,name:name||'',kind:kind||c.kinds[0],start:'',end:'',billingPct:'',invoiceDate:'',deliverable:''});
  return code;
 }
 function suggest(o){
  const c=typeConfig(o),l=o.projectLifecycle;if(!c||l.phases.length)throw Error('Suggested phases can only be added to an empty phase list.');
  let list=c.suggest;
  if(o.type===TYPES[3]&&l.mode==='Periodic')list=[['Mobilization','Mobilization'],['Recurring maintenance / service','Recurring service'],['Final acceptance','Acceptance']];
  if(o.type===TYPES[0]&&o.rentalPlan?.startMode==='Operate from start')list=list.filter(([,kind])=>kind!=='Foundation / construction');
  if(o.type===TYPES[2]&&l.mode==='Local supply')list=[['Procurement','Procurement'],['Local transport','Logistics / import'],['Delivery & acceptance','Delivery / acceptance']];
  list.forEach(([name,kind])=>addPhase(o,kind,name));
 }
 function hasPhaseReference(o,match){
  return ['plan','actual'].some(l=>Object.values(o.data?.[l]||{}).some(rows=>Array.isArray(rows)&&rows.some(r=>match(r.phaseId)||(r.poInvoiceItems||[]).some(x=>match(x.phaseCode)))))||(o.projectLifecycle?.payments||[]).some(r=>match(r.phaseId))||(o.projectLifecycleActual?.payments||[]).some(r=>match(r.phaseId))||Object.keys(o.projectLifecycleActual?.progress||{}).some(match);
 }
 function anyPhaseReference(o){return hasPhaseReference(o,Boolean);}
 function inUse(o,code){return hasPhaseReference(o,id=>id===code);}
 function removePhase(o,code){
  const l=o.projectLifecycle,i=l?.phases?.findIndex(p=>p.code===code)??-1;
  if(i<0||inUse(o,code))return false;
  l.phases.splice(i,1);
  if(!l.phases.length&&!anyPhaseReference(o))l.nextPhase=1;
  return true;
 }
 function assignPhase(o,r,key,strict=false){
  if(!enabled(o))return r.phaseId||'';
  const ps=phaseRows(o);
  if(r.phaseId){if(!phase(o,r.phaseId))throw Error('Unknown execution phase '+r.phaseId+'.');return r.phaseId;}
  if(ps.length===1)return ps[0].code;
  const a=r.start||r.date,b=r.end||r.date;
  const matches=ps.filter(p=>validDate(a)&&validDate(b)&&validDate(p.start)&&validDate(p.end)&&p.start<=a&&b<=p.end);
  if(matches.length===1)return matches[0].code;
  if(strict)throw Error('Choose an Execution Phase Code for each cost or regular invoice. Dates must identify one phase, or select the code explicitly.');
  return '';
 }
 function syncCostPhase(o,r){
  if(!enabled(o)||o.type!==TYPES[0]||!r.phaseId)return;
  const p=phase(o,r.phaseId);
  if(p)r.rentalPhase=p.kind==='Foundation / construction'?'Setup':'Operations';
 }
 function validatePayments(o,rows){
  if(!Array.isArray(rows)||rows.length>500)throw Error('Payment schedule must contain at most 500 rows.');
  const refs=new Set();
  for(const r of rows){const ref=txt(r.ref).toLowerCase();if(!ref||ref.length>120||refs.has(ref)||!phase(o,r.phaseId)||!validDate(r.date)||!amount(r.amount)||Number(r.amount)<=0)throw Error('Each payment requires a unique reference, phase, date and positive amount.');refs.add(ref);}
 }
 function validateProgress(o,rows){
  if(!rows||typeof rows!=='object'||Array.isArray(rows)||Object.keys(rows).length>50)throw Error('Invalid phase progress records.');
  for(const [id,r] of Object.entries(rows)){if(!phase(o,id)||!percent(r.percent)||r.start&&!validDate(r.start)||r.end&&!validDate(r.end)||r.end&&(!r.start||r.end<r.start)||r.end&&Number(r.percent)!==100||r.percent!==''&&r.percent!=null&&Number(r.percent)>0&&!r.start)throw Error(id+': check actual dates and progress percentage; completion requires 100%.');}
 }
 function validate(o,{strict=false,auto=false}={}){
  if(!enabled(o))return;
  const c=typeConfig(o),l=o.projectLifecycle;
  if(!c||l.type!==o.type||!c.billing.includes(l.billingModel)||l.billingTiming!=null&&!billingTimings.includes(l.billingTiming)||!Array.isArray(l.phases)||l.phases.length>50||!Number.isInteger(l.nextPhase)||l.nextPhase<1||l.nextPhase>1000)throw Error('Project definition does not match the selected project type.');
  const C=root.ProjectBudgetCommercial,method=C?.pricingMethod(o);
  if(method&&(!C.pricingMethods.includes(method)||o.type===TYPES[0]))throw Error('Invalid invoice pricing method.');
  if(!o.boqPlan&&method==='Mixed'&&(strict||l.fixedContractValue!=='')){const c=C.contract(o);if(!amount(l.fixedContractValue)||Number(l.fixedContractValue)<=0||c.before===null||C.money(l.fixedContractValue)>=c.before)throw Error('Enter the fixed contract portion, less than the total contract value.');}
  const codes=new Set(),names=new Set();let pct=0;
  for(const p of l.phases){
   const name=txt(p.name);if(!codeFormat.test(p.code)||codes.has(p.code)||!name||name.length>100||names.has(name.toLowerCase())||!c.kinds.includes(p.kind)||+p.code.slice(1)>=l.nextPhase)throw Error('Each execution phase must have a distinct name, code and valid type.');
   codes.add(p.code);names.add(name.toLowerCase());
   if((p.start&&!validDate(p.start))||(p.end&&!validDate(p.end))||(p.start&&p.end&&p.end<p.start)||strict&&(!p.start||!p.end))throw Error(p.code+': enter valid start and end dates.');
   if(p.start&&o.projectStart&&p.start<o.projectStart||p.end&&o.projectEnd&&p.end>o.projectEnd)throw Error(p.code+': phase dates must stay within the project schedule.');
   if(!percent(p.billingPct)||p.invoiceDate&&!validDate(p.invoiceDate))throw Error(p.code+': check invoice percentage and invoice date.');
   pct+=Number(p.billingPct||0);
   if(C?.measured(o)&&(p.invoiceQty||p.invoiceRate||p.invoiceUnit||method==='Mixed'&&Number(p.billingPct)>0))C.measuredAmount(o,{...p,fixedBillingPct:p.billingPct},{strict:true});
  }
  if(pct>100.000001)throw Error('Phase invoice percentages cannot exceed 100%.');
  if(o.type===TYPES[2]&&!['Local supply','Imported supply','Mixed supply'].includes(l.mode))throw Error('Choose local, imported or mixed supply.');
  if(o.type===TYPES[3]&&!['One-time','Periodic'].includes(l.mode))throw Error('Choose one-time or periodic service.');
  if(l.retentionEnabled==='No'&&Number(o.retentionPct)>0||strict&&l.retentionEnabled==='Yes'&&!(Number(o.retentionPct)>0))throw Error('Complete the retention percentage or select No.');
  for(const k of ['contractUnitPrice','serviceVisits','serviceRate'])if(l[k]!==''&&l[k]!=null&&(!amount(l[k])||Number(l[k])<=0))throw Error('Enter positive contract unit prices or service quantities.');
  if(l.contractQuantity!==''&&l.contractQuantity!=null&&(!amount(l.contractQuantity)||Number(l.contractQuantity)<=0))throw Error('Enter a positive contracted quantity.');
  if(strict){
   if(!validDate(o.projectStart)||!validDate(o.projectEnd)||!validDate(o.projectDelivery)||!l.phases.length||!txt(l.deliveryTerms)||!txt(l.acceptanceCriteria))throw Error('Complete the project dates, phases, delivery and acceptance requirements before submitting.');
   if(o.type===TYPES[0]){
    const p=o.rentalPlan;if(!p||!root.ProjectBudgetRental)throw Error('Complete the rental contract before submitting.');
    root.ProjectBudgetRental.validate(o);
    if(!l.phases.some(x=>x.kind==='Operating')||p.startMode==='Set up then operate'&&!l.phases.some(x=>x.kind==='Foundation / construction'))throw Error('Define operating and required setup phases.');
    for(const x of l.phases){if(x.kind==='Operating'&&(x.start<p.plannedStart||x.end>p.end))throw Error(x.code+': operating phase must match the rental period.');if(x.kind==='Foundation / construction'&&(p.startMode==='Operate from start'||x.start<p.setupStart||x.end>=p.plannedStart))throw Error(x.code+': setup must precede commissioning.');}
    if(p.revenueMode!=='Fixed monthly'&&(!amount(l.contractQuantity)||Number(l.contractQuantity)<=0||!txt(l.unit)||!(Number(p.forecast)>0)))throw Error('Enter contracted production quantity, unit and positive monthly forecast.');
   }
   if(o.type===TYPES[1]&&!l.phases.some(x=>x.kind==='Construction / fabrication'))throw Error('Define the construction or fabrication work phases.');
   if(o.type===TYPES[2]&&(!l.phases.some(x=>x.kind==='Delivery / acceptance')||!l.phases.some(x=>x.kind==='Procurement')||l.mode!=='Local supply'&&(!txt(l.origin)||!txt(l.incoterm))))throw Error('Define procurement and delivery phases; imported supply also requires origin and delivery terms.');
   if(o.type===TYPES[3]&&(!l.phases.some(x=>x.kind===(l.mode==='Periodic'?'Recurring service':'One-time service'))||l.mode==='Periodic'&&!txt(l.frequency)))throw Error('Define service phases and the recurrence frequency where applicable.');
  }
  for(const lane of ['plan','actual']){
   for(const [key,rows] of Object.entries(o.data?.[lane]||{})){
    for(const r of rows||[]){
     if(key==='billing'&&!['Invoice','Issued invoice'].includes(r.kind))continue;
     if(o.type===TYPES[1]&&o.constructionBudgetVersion===1&&!r.phaseId&&(key!=='billing'||lane==='plan'&&r.constructionForecast===true&&['Percentage','Fixed Amount'].includes(r.invoiceInputMode)))continue;
     const id=assignPhase(o,r,key,true);if(auto)r.phaseId=id;
     if(!r.phaseId&&!auto)throw Error('Select the execution phase on every cost and regular invoice.');
     if(key!=='billing'&&o.type===TYPES[0]&&auto)syncCostPhase(o,r);
    }
   }
  }
  if(C?.measured(o))for(const lane of ['plan','actual'])C.validatePricing(o,o.data?.[lane]?.billing||[]);
  validatePayments(o,l.payments||[]);validatePayments(o,o.projectLifecycleActual?.payments||[]);validateProgress(o,o.projectLifecycleActual?.progress||{});
 }
 const billingRows=(o,prefix)=>{
  if(!enabled(o))return [];
  const C=root.ProjectBudgetCommercial, measured=C?.measured(o);
  const rated=phaseRows(o).filter(p=>measured?(p.invoiceQty||p.invoiceRate||p.invoiceUnit||C.pricingMethod(o)==='Mixed'&&Number(p.billingPct)>0):Number(p.billingPct)>0);
  if(!rated.length||rated.some(p=>!validDate(p.invoiceDate||p.end)))throw Error('Enter phase billing inputs and invoice dates.');
  if(!measured&&rated.reduce((n,p)=>n+Number(p.billingPct),0)>100.000001)throw Error('Phase billing percentages exceed 100%.');
  if(!amount(o.projectValueBeforeVat)||Number(o.projectValueBeforeVat)<=0)throw Error('Enter the contract value before VAT.');
  const rows=rated.map(p=>{
   const row={mode:'Detailed',kind:'Invoice',invoice:prefix+'-'+p.code,date:p.invoiceDate||p.end,milestone:p.end,phaseId:p.code,phaseForecast:true};
   if(measured){Object.assign(row,{invoiceQty:p.invoiceQty||'',invoiceUnit:p.invoiceUnit||'',invoiceRate:p.invoiceRate||'',fixedBillingPct:C.pricingMethod(o)==='Mixed'?p.billingPct||'':''});C.applyMeasured(o,row,true);}
   else Object.assign(row,{invoiceInputMode:'Percentage',billingPercent:p.billingPct,gross:C?C.mul(C.money(o.projectValueBeforeVat),C.percent(p.billingPct,'Phase billing percentage'))/100:Math.round(Number(o.projectValueBeforeVat)*Number(p.billingPct))/100});
   return row;
  });
  if(measured)C.validatePricing(o,rows);
  return rows;
 };
 root.ProjectBudgetLifecycle=Object.freeze({TYPES,typeConfig,billingTimings,billingTiming,enabled,phaseRows,phase,choices,create,populated,resetType,addPhase,suggest,inUse,removePhase,assignPhase,syncCostPhase,validate,validatePayments,validateProgress,billingRows,validDate});
})(typeof window==='object'?window:globalThis);
