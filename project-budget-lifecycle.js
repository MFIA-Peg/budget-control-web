/* Project definition and payment schedule, independent of cost and billing records. */
(function(root){
 'use strict';
 const TYPES=['Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services'];
 const configs=[
 {billing:['Monthly rental','Production quantity','Fixed + production','Milestone / mixed'],help:'Define setup and operating dates, and commercial terms.'},
 {billing:['Milestones','Progress billing','Fixed lump sum','Mixed'],help:'Define the contract scope, delivery and acceptance.'},
 {billing:['Delivery batches','Single delivery','Milestones','Mixed'],help:'Define the supply scope, delivery and import terms.'},
 {billing:['One-time service','Recurring service','Milestones','Mixed'],help:'Define service type, frequency and terms.'}
 ];
 const typeConfig=o=>configs[TYPES.indexOf(o.type)];
 const billingTimings=['Monthly / Periodic','Milestone / Progress'];
 const billingTiming=o=>billingTimings.includes(o?.projectLifecycle?.billingTiming)?o.projectLifecycle.billingTiming:((o?.type===TYPES[0]&&!['Milestone / mixed'].includes(o?.projectLifecycle?.billingModel))||o?.projectLifecycle?.billingModel==='Recurring service'||o?.type===TYPES[3]&&o?.projectLifecycle?.mode==='Periodic'?billingTimings[0]:billingTimings[1]);
 const enabled=o=>o?.projectLifecycle?.version===1;
 const validDate=v=>typeof v==='string'&&/^\d{4}-\d{2}-\d{2}$/.test(v)&&v>='1900-01-01'&&v<='2199-12-31'&&Number.isFinite(Date.parse(v))&&new Date(v).toISOString().slice(0,10)===v;
 const txt=v=>typeof v==='string'?v.trim():'';
 const amount=v=>v!==''&&v!=null&&/^\d+(?:\.\d+)?$/.test(String(v))&&Number.isFinite(Number(v))&&Number(v)<=1e12;
 const percent=v=>v===''||v==null||amount(v)&&Number(v)<=100;
 function create(o){
  const c=typeConfig(o);if(!c)throw Error('Select a project type first.');
  return {version:1,type:o.type,billingTiming:o.type===TYPES[0]?billingTimings[0]:billingTimings[1],...(o.type!==TYPES[0]&&root.ProjectBudgetCommercial?.enabled(o)&&!['plan','actual'].some(lane=>(o.data?.[lane]?.billing||[]).some(r=>['Invoice','Issued invoice'].includes(r.kind)))?{pricingMethod:'Lump Sum',fixedContractValue:''}:{}),mode:TYPES[2]===o.type?'Local supply':TYPES[3]===o.type?'One-time':'',billingModel:o.type===TYPES[0]?({'Fixed monthly':'Monthly rental','Production quantity':'Production quantity','Fixed + production':'Fixed + production'})[o.rentalPlan?.revenueMode]||c.billing[0]:c.billing[0],retentionEnabled:Number(o.retentionPct||0)>0?'Yes':'No',deliveryTerms:'',acceptanceCriteria:'',incoterm:'',origin:'',contractQuantity:'',unit:'',contractUnitPrice:'',frequency:'',serviceVisits:'',serviceRate:'',scope:'',payments:[]};
 }
 function populated(o){return ['plan','actual'].some(l=>Object.values(o.data?.[l]||{}).some(r=>Array.isArray(r)&&r.length));}
 function resetType(o,next){
  if(next===o.type)return false;
  if(!TYPES.includes(next))throw Error('Choose a project type.');
  // Preserve existing financial records when changing project type.
  const actual=o.projectLifecycleActual;
  if(populated(o)||o.constructionPurchases?.length||o.projectLifecycle?.payments?.length||actual?.payments?.length||o.rentalActual)throw Error('This budget contains cost, billing, payment entries. Reconcile those entries before changing the project type.');
  const nextDefinition=create({...o,type:next,rentalPlan:undefined});
  delete o.rentalPlan;
  o.type=next;o.projectCategory=next;o.projectLifecycle=nextDefinition;delete o.constructionBudgetVersion;delete o.constructionPurchases;delete o.constructionPricingReference;if(next===TYPES[1])o.constructionBudgetVersion=1;
  return true;
 }
 function validatePayments(rows){
  if(!Array.isArray(rows)||rows.length>500)throw Error('Payment schedule must contain at most 500 rows.');
  const refs=new Set();for(const r of rows){const ref=txt(r.ref).toLowerCase();if(!ref||ref.length>120||refs.has(ref)||!validDate(r.date)||!amount(r.amount)||Number(r.amount)<=0)throw Error('Each payment requires a unique reference, date and positive amount.');refs.add(ref);}
 }
 function validate(o,{strict=false}={}){
  if(!enabled(o))return;
  const c=typeConfig(o),l=o.projectLifecycle,C=root.ProjectBudgetCommercial,method=C?.pricingMethod(o);
  if(!c||l.type!==o.type||!c.billing.includes(l.billingModel)||l.billingTiming!=null&&!billingTimings.includes(l.billingTiming))throw Error('Project definition does not match the selected project type.');
  if(method&&(!C.pricingMethods.includes(method)||o.type===TYPES[0]))throw Error('Invalid invoice pricing method.');
  if(method==='Mixed'&&(strict||l.fixedContractValue!=='')){const c=C.contract(o);if(!amount(l.fixedContractValue)||Number(l.fixedContractValue)<=0||c.before===null||C.money(l.fixedContractValue)>=c.before)throw Error('Enter the fixed contract portion, less than the total contract value.');}
  if(o.type===TYPES[2]&&!['Local supply','Imported supply','Mixed supply'].includes(l.mode))throw Error('Choose local, imported or mixed supply.');
  if(o.type===TYPES[3]&&!['One-time','Periodic'].includes(l.mode))throw Error('Choose one-time or periodic service.');
  if(l.retentionEnabled==='No'&&Number(o.retentionPct)>0||strict&&l.retentionEnabled==='Yes'&&!(Number(o.retentionPct)>0))throw Error('Complete the retention percentage or select No.');
  for(const k of ['contractUnitPrice','serviceVisits','serviceRate','contractQuantity'])if(l[k]!==''&&l[k]!=null&&(!amount(l[k])||Number(l[k])<=0))throw Error('Enter positive contract unit prices or quantities.');
  if(strict){
   if(!validDate(o.projectStart)||!validDate(o.projectEnd)||!validDate(o.projectDelivery)||!txt(l.deliveryTerms)||!txt(l.acceptanceCriteria))throw Error('Complete the project dates, delivery and acceptance requirements before submitting.');
   if(o.type===TYPES[0]){
    const p=o.rentalPlan;if(!p||!root.ProjectBudgetRental)throw Error('Complete the rental contract before submitting.');root.ProjectBudgetRental.validate(o);
    if(p.revenueMode!=='Fixed monthly'&&(!amount(l.contractQuantity)||Number(l.contractQuantity)<=0||!txt(l.unit)||!(Number(p.forecast)>0)))throw Error('Enter contracted production quantity, unit and positive monthly forecast.');
   }
   if(o.type===TYPES[2]&&l.mode!=='Local supply'&&(!txt(l.origin)||!txt(l.incoterm)))throw Error('Complete origin and import delivery terms.');
   if(o.type===TYPES[3]&&l.mode==='Periodic'&&!txt(l.frequency))throw Error('Complete service recurrence.');
  }
  if(C?.measured(o))for(const lane of ['plan','actual'])C.validatePricing(o,o.data?.[lane]?.billing||[]);
  validatePayments(l.payments||[]);validatePayments(o.projectLifecycleActual?.payments||[]);
 }
 root.ProjectBudgetLifecycle=Object.freeze({TYPES,typeConfig,billingTimings,billingTiming,enabled,create,populated,resetType,validate,validatePayments,validDate});
})(typeof window==='object'?window:globalThis);
