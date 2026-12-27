/* Budget forecast calculations. Values are SAR cents; percentages use two decimals.
   No tax invoice is issued by this planning module. Actual receipts remain recorded separately. */
((root)=>{
 'use strict';
 const VERSION=1, ADV='Advance expected', INV='Invoice';
 const money=v=>Math.round((Number(v)+Number.EPSILON)*100);
 const num=(v,label,nullable=false)=>{
   if(v===undefined||v===null||String(v).trim()===''){if(nullable)return null;throw Error('Enter '+label+'.');}
   if(!/^\d{1,12}(\.\d{1,2})?$/.test(String(v)))throw Error(label+' must be non-negative with up to two decimal places.');
   return money(v);
 };
 const percent=(v,label,nullable=false)=>{
   const x=num(v,label,nullable);if(x!==null&&x>10000)throw Error(label+' must be 0–100%.');return x;
 };
 const mul=(c,bp)=>Number((BigInt(c)*BigInt(bp)+5000n)/10000n);
 const date=v=>typeof v==='string'&&/^\d{4}-\d{2}-\d{2}$/.test(v)&&Number.isFinite(Date.parse(v))&&new Date(v+'T00:00:00Z').toISOString().slice(0,10)===v;
 const dayOffset=(base,days)=>{
   if(!date(base))return '';
   if(days===''||days==null)days=0;
   if(!/^\d{1,4}$/.test(String(days))||Number(days)>3650)throw Error('Enter payment or retention days between 0 and 3650.');
   const result=new Date(Date.parse(base)+Number(days)*86400000).toISOString().slice(0,10);if(!date(result))throw Error('Due date exceeds supported dates.');return result;
 };
 const bases=['Invoice date','Milestone date','Customer delivery','Project closure','Fixed date'];
 const enabled=o=>o.commercialTermsVersion===VERSION;
 function defaults(o){
   const before=o.projectValueBeforeVat,after=o.projectValueAfterVat;
   let rate='';
   if(before!==''&&before!=null&&after!==''&&after!=null&&Number(before)>0&&Number(after)>=Number(before)){
     const b=Math.round((Number(after)/Number(before)-1)*10000);
     if(b>=0&&b<=10000&&money(after)===money(before)+mul(money(before),b))rate=String(b/100);
   }
   const legacyAdvance=(o.data?.plan?.billing||[]).find(r=>r.kind===ADV);
   return {commercialTermsVersion:VERSION,projectVatRate:rate,advanceEnabled:Number(o.advancePct)>0?'Yes':'No',
    advanceTreatment:'Recovered from later invoices',advancePct:o.advancePct||0,advanceRecoveryPct:o.advancePct||0,advanceInvoiceDate:legacyAdvance?.date||'',
    advancePaymentDays:legacyAdvance?.date&&legacyAdvance?.due?Math.max(0,Math.round((Date.parse(legacyAdvance.due)-Date.parse(legacyAdvance.date))/86400000)):0,
    retentionPct:o.retentionPct||0,retentionBasis:'Customer delivery',retentionDays:0,retentionTerms:'',
    paymentBasis:'Invoice date',paymentDays:0,paymentTerms:''};
 }
 function contract(o){
   const before=num(o.projectValueBeforeVat,'project value before VAT',true),rate=percent(o.projectVatRate,'VAT rate',true);
   const tax=before===null||rate===null?null:mul(before,rate);
   return {before,rate,tax,total:tax===null?null:before+tax};
 }
 function terms(o){
   const c=contract(o),boq=o.boqPlan||null;
   let advance,recovery,advanceTarget=null,advanceMode;
   if(boq){
     const v=num(boq.revenueValue,'allocated contract revenue'),target=num(boq.advanceAmount,'allocated advance');
     if(c.before!==v||target>v||!['none','included','recoverable'].includes(boq.advanceMode))throw Error('Refresh the BOQ forecast from the approved allocation.');
     if((o.advanceEnabled==='Yes')!==(target>0))throw Error('Advance setting must match the BOQ allocation.');
     advanceMode=boq.advanceMode;advanceTarget=target;advance=v>0?Math.round(target/v*10000):0;recovery=target&&boq.advanceMode==='recoverable'?percent(boq.recoveryPct,'approved advance recovery percentage'):0;
   }else{
     advance=o.advanceEnabled==='Yes'?percent(o.advancePct,'advance invoice percentage'):0;
     if(!['Yes','No'].includes(o.advanceEnabled))throw Error('Choose whether the contract has an advance payment.');
     const treatment=o.advanceTreatment||'Recovered from later invoices';
     if(!['Part of contract billing allocation','Recovered from later invoices'].includes(treatment))throw Error('Choose the advance treatment.');
     advanceMode=advance?(treatment==='Part of contract billing allocation'?'included':'recoverable'):'none';
     recovery=advanceMode==='recoverable'?percent(o.advanceRecoveryPct,'advance recovery percentage'):0;
     if(o.advanceEnabled==='Yes'&&advance===0)throw Error('Enter a positive advance invoice percentage, or select No.');
   }
   const retention=percent(o.retentionPct??0,'retention percentage');
   if(!bases.includes(o.paymentBasis)||!bases.includes(o.retentionBasis))throw Error('Choose payment and retention date bases.');
   for(const [v,l] of [[o.paymentDays,'payment days'],[o.retentionDays,'retention days'],[o.advancePaymentDays,'advance payment days']])if(!/^\d{1,4}$/.test(String(v??0))||Number(v??0)>3650)throw Error('Enter '+l+' from 0 to 3650.');
   if(advance&&recovery===0&&!boq&&advanceMode==='recoverable')throw Error('Enter a positive advance recovery percentage.');
   return {...c,advance,recovery,retention,advanceTarget,advanceMode};
 }
 function basisDate(o,r,basis,fixed){
   if(basis==='Invoice date')return r.date;
   if(basis==='Milestone date')return r.milestone;
   if(basis==='Customer delivery')return o.projectDelivery;
   if(basis==='Project closure')return o.projectEnd;
   if(basis==='Fixed date')return fixed;
   return '';
 }
 function forecastDays(o,r){
   if(r.forecastCollectionDays==null||r.forecastCollectionDays==='')return null;
   if(o.type!=='Industrial Construction & Fabrication'||o.constructionBudgetVersion!==1||o.boqPlan||![INV,ADV].includes(r.kind))throw Error('Collection Days applies only to construction forecast invoices.');
   const value=r.forecastCollectionDays;if(!/^\d{1,4}$/.test(String(value))||Number(value)>3650)throw Error('Enter collection days from 0 to 3650.');
   return Number(value);
 }
 function dateTerms(o,r,advance=false){
   const forecast=forecastDays(o,r);
   if(advance)return {due:dayOffset(r.date,forecast??o.advancePaymentDays),retentionDue:''};
   const basis=o.paymentBasis,days=o.paymentDays;
   const collection=forecast!==null?dayOffset(r.date,forecast):dayOffset(basisDate(o,r,basis,o.paymentFixedDate),basis==='Fixed date'?0:days);
   const retention=Number(o.retentionPct)>0?dayOffset(basisDate(o,r,o.retentionBasis,o.retentionFixedDate),o.retentionBasis==='Fixed date'?0:o.retentionDays):'';
   return {due:collection,retentionDue:retention};
 }
 // Invoice pricing is independent of the payment schedule. Legacy and rental
 // contracts keep their original calculation paths.
 const pricingMethods=['Lump Sum','Unit Rate','Mixed'];
 const pricingMethod=o=>o.projectLifecycle?.pricingMethod||'';
 const measured=o=>!o.boqPlan&&['Unit Rate','Mixed'].includes(pricingMethod(o));
 const present=v=>v!=null&&String(v).trim()!=='';
 function decimal4(v,label){
   if(!/^\d{1,12}(\.\d{1,4})?$/.test(String(v)))throw Error(label+' must be non-negative with up to four decimal places.');
   const [whole,part='']=String(v).split('.');
   return BigInt(whole)*10000n+BigInt((part+'0000').slice(0,4));
 }
 function measuredAmount(o,r,{strict=true}={}){
   if(!measured(o))throw Error('Choose a measured invoice method.');
   const mixed=pricingMethod(o)==='Mixed',hasUnit=present(r.invoiceQty)||present(r.invoiceRate)||present(r.invoiceUnit);
   let fixed=0,variable=0;
   if(mixed){
     const base=num(o.projectLifecycle.fixedContractValue,'fixed lump sum contract portion',!strict), total=contract(o).before;
     if(base===null||total===null){if(!strict)return null;throw Error('Enter the fixed contract portion and total contract value.');}
     if(base<=0||base>=total)throw Error('The fixed contract portion must be positive and less than the project value.');
     const pct=percent(r.fixedBillingPct??'0','fixed component progress',true)||0;
     fixed=mul(base,pct);
   }else if(present(r.fixedBillingPct)&&Number(r.fixedBillingPct)!==0)throw Error('Fixed progress is only available for Mixed billing.');
   if(hasUnit||!mixed){
     if(!present(r.invoiceQty)||!present(r.invoiceRate)||!present(r.invoiceUnit)){if(!strict)return null;throw Error('Enter quantity, unit and agreed selling rate.');}
     if(String(r.invoiceUnit).trim().length>60)throw Error('Unit of measure is too long.');
     const qty=decimal4(r.invoiceQty,'Invoice quantity'),rate=decimal4(r.invoiceRate,'Invoice unit rate');
     if(qty<=0n||rate<=0n)throw Error('Quantity and selling rate must be positive.');
     const cents=(qty*rate+500000n)/1000000n;
     if(cents>99999999999999n)throw Error('Measured invoice value exceeds the supported limit.');
     variable=Number(cents);
   }
   const value=fixed+variable;
   if(value>99999999999999)throw Error('Invoice value exceeds the supported limit.');
   if(value<=0){if(!strict)return null;throw Error('Enter a positive invoice component.');}
   return value;
 }
 function applyMeasured(o,r,strict){
   if(r.kind==='Invoice'&&(r.invoiceInputMode==='PO Details'||o.type==='Industrial Construction & Fabrication'&&o.constructionBudgetVersion===1&&r.constructionForecast===true&&['Percentage','Fixed Amount'].includes(r.invoiceInputMode)))return false;
   if(!measured(o))return false;
   const value=measuredAmount(o,r,{strict});r.invoiceInputMode='Measured';
   r.gross=value===null?'':value/100;
   return true;
 }
 function validatePricing(o,rows){
   if(o.boqPlan){if(rows.some(r=>['Invoice','Issued invoice'].includes(r.kind)&&r.invoiceInputMode!=='BOQ'))throw Error('Use the BOQ entitlement or certified invoice link for this budget.');return;}
  if(pricingMethod(o)!=='Mixed')return;
   let points=0;for(const r of rows)if(['Invoice','Issued invoice'].includes(r.kind))points+=percent(r.fixedBillingPct??'0','fixed component progress',true)||0;
   if(points>10000)throw Error('Total fixed component billing cannot exceed 100%.');
 }
 function actualTerms(o,r,{strict=false}={}){
   if(!['Issued invoice','Issued advance invoice'].includes(r.kind))return r;
   const advance=r.kind==='Issued advance invoice',dates=dateTerms(o,r,advance),out={...r,vatRate:o.projectVatRate,due:dates.due};
   for(const k of ['paymentBasis','paymentDays','collectionOverride','retentionOverride','retentionAmount'])delete out[k];
   if(advance)out.retentionDue='';else{
     out.hold=Number(o.retentionPct||0);out.recoveryPct=o.advanceEnabled==='Yes'?Number(o.advanceRecoveryPct||0):0;out.retentionDue=dates.retentionDue;
     const c=contract(o);
     applyMeasured(o,out,strict);
     if(out.invoiceInputMode==='Percentage'){
       const p=percent(out.billingPercent,'invoice progress percentage',!strict);out.gross=p!==null&&c.before!==null?mul(c.before,p)/100:'';
     }else{const amount=num(out.gross,'invoice amount',!strict);out.billingPercent=amount!==null&&c.before>0?Math.round(amount/c.before*10000)/100:'';}
   }
   if(strict&&(!date(dates.due)||dates.due<r.date||(!advance&&Number(o.retentionPct)>0&&(!date(dates.retentionDue)||dates.retentionDue<r.date))))throw Error('Invoice due dates must follow the conditions defined in Budget Information.');
   return out;
 }
 function invoiceValue(o,r,rate,applied,held,appliedTax=mul(applied,rate)){
   const booked=num(r.gross,'invoice amount'),vat=mul(booked,rate),total=booked+vat;
   return {booked,vat,total,held,applied,appliedTax,adjustment:applied+appliedTax,net:total-held-applied-appliedTax};
 }
 function prepare(o,rows,{strict=true}={}){
   const t=terms(o), regular=rows.filter(x=>x.kind===INV),advances=rows.filter(x=>x.kind===ADV);
   if(advances.length>1||rows.some(x=>![INV,ADV].includes(x.kind)))throw Error('Reconcile the older advance or separate retention release before using contract billing terms.');
   if(t.before===null||t.rate===null){
     if(rows.length&&strict)throw Error('Enter the project value before VAT and VAT rate in Budget Information.');
     return {rows:rows.map(x=>({...x})),terms:t,unrecovered:0};
   }
   if(t.advance&&t.before===0)throw Error('An advance requires a positive project value.');
   const target=t.advanceTarget??mul(t.before,t.advance), prior=advances[0], prefix=o.po?.trim()||o.ref;
   const advanceDate=o.advanceInvoiceDate||'';
   const advanceDue=dayOffset(advanceDate,forecastDays(o,prior||{kind:ADV})??o.advancePaymentDays);
   if(target&&!date(advanceDate)&&strict&&(regular.length||prior))throw Error('Enter the advance invoice date in Budget Information.');
   const sorted=regular.map((r,i)=>({...r,_seq:i})).sort((a,b)=>String(a.date).localeCompare(String(b.date))||a._seq-b._seq);
   validatePricing(o,regular);
   let recovered=0,recoveredVat=0;const seen=new Set();
   for(const r of sorted){
     for(const k of ['paymentBasis','paymentDays','collectionOverride','retentionOverride'])delete r[k];
     applyMeasured(o,r,strict);
     if(r.invoiceInputMode==='Percentage'){
       const p=percent(r.billingPercent,'invoice percentage',!strict);r.gross=p!==null?mul(t.before,p)/100:'';
     }
     const amount=num(r.gross,'regular invoice value',!strict);
     if(r.invoiceInputMode!=='Percentage')r.billingPercent=amount!==null&&t.before>0?Math.round(amount/t.before*10000)/100:'';
     if(!r.invoice?.trim()||!date(r.date)||!amount){if(strict)throw Error('Enter an invoice reference, date and positive value.');for(const key of ['vatAmount','totalWithVat','advanceVatApplied','netCollectibleWithVat','advance','due','retentionDue'])delete r[key];continue;}
     const key=r.invoice.trim().toLowerCase();if(seen.has(key))throw Error('Invoice references must be unique.');seen.add(key);
     const dates=dateTerms(o,r);
     if(!date(dates.due)||dates.due<r.date){if(strict)throw Error('A regular invoice needs a valid collection date on or after the invoice date.');}
     if(t.retention&&(!date(dates.retentionDue)||dates.retentionDue<r.date)){if(strict)throw Error('Enter a valid retention release condition/date on or after the invoice date.');}
     const hold=mul(amount,t.retention),recovery=Math.min(target-recovered,mul(amount,t.recovery),amount-hold);
     if(recovery&&(!advanceDue||advanceDue>dates.due)){if(strict)throw Error('The advance must be expected before the invoice collection that consumes it.');}
     recovered+=recovery;const advanceVat=mul(recovered,t.rate)-recoveredVat;recoveredVat+=advanceVat;
     const v=invoiceValue(o,r,t.rate,recovery,hold,advanceVat);
     if(r.invoiceInputMode==='PO Details'){const netBefore=amount-hold-recovery,netVat=mul(netBefore,t.rate);r.forecastRetentionVat=(v.vat-advanceVat-netVat)/100;v.vat=netVat+advanceVat;v.total=amount+v.vat;v.net=netBefore+netVat;}else delete r.forecastRetentionVat;
     Object.assign(r,{hold:t.retention/100,advance:recovery/100,vatRate:t.rate/100,vatAmount:v.vat/100,totalWithVat:v.total/100,
       advanceVatApplied:v.appliedTax/100,netCollectibleWithVat:v.net/100,due:dates.due,retentionDue:dates.retentionDue,
       basis:'Fixed date',creditDays:forecastDays(o,r)??o.paymentDays});
     delete r.retentionAmount;
   }
   if(t.advanceMode==='included'&&strict&&sorted.reduce((s,r)=>s+(num(r.gross,'regular invoice value',true)||0),0)+target>t.before)throw Error('Regular invoices plus included advance cannot exceed the contract value.');
   const final=sorted.sort((a,b)=>a._seq-b._seq).map(({_seq,...r})=>r);
   if(target&&date(advanceDate)){
     const invoice=prior?.invoice?.trim()||prefix+'-ADV';if(seen.has(invoice.toLowerCase()))throw Error('Advance invoice reference duplicates a regular invoice.');
     const row={...prior,mode:'Detailed',kind:ADV,invoice,date:advanceDate,due:advanceDue,gross:target/100,vatRate:t.rate/100};
     const v=invoiceValue(o,row,t.rate,0,0);Object.assign(row,{vatAmount:v.vat/100,totalWithVat:v.total/100,advanceVatApplied:0,netCollectibleWithVat:v.total/100});final.push(row);
   }
   return {rows:final,terms:t,unrecovered:t.advanceMode==='included'?0:target-recovered};
 }
 root.ProjectBudgetCommercial={VERSION,bases,enabled,defaults,contract,terms,prepare,actualTerms,invoiceValue,dateTerms,dayOffset,mul,money,percent,pricingMethods,pricingMethod,measured,measuredAmount,applyMeasured,validatePricing};
 if(typeof module==='object'&&module.exports)module.exports=root.ProjectBudgetCommercial;
})(typeof window==='object'?window:globalThis);
