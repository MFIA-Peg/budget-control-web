/* Construction budget workbook contract and deterministic weekly cash model.
   All source workbook totals are advisory. No write to the official PO or invoices. */
(function(root){
'use strict';
const TYPE='Industrial Construction & Fabrication', DAY=86400000;
const CC=root.ProjectBudgetCostCenters||(typeof require==='function'?(require('./project-budget-cost-centers.js'),root.ProjectBudgetCostCenters):null);
const names=['1- Manpower Cost','2- Logistic Cost','3- PEG Asset required','4- Rental Asset required','5- Material Cost','6- Tools Cost','7- Other Cost','8-Purcha PEG Asset','9- Consumables Cost','Revenue'];
const BC=root.ProjectBudgetBenchmarks||(typeof require==='function'?(require('./project-budget-benchmarks.js'),root.ProjectBudgetBenchmarks):null);
const common=['Payment Days','Line Reference'],purchaseCommon=[...common,'Purchase VAT (%)'],DEFAULT_PURCHASE_VAT=15;
const headers=[
 ['Shift','Location','Category','Name/Designation','Status','Count','From Date','To Date','Labor Pay Basis','Labor Rate (SAR)','Benefits (%)','Work Calendar','Line Reference'],
 ['Service Title','Date','Count','Unit Rate',...purchaseCommon],
 ['Asset Required Title','From Date','To Date','QTY','Unit Asset Value','Useful Life (Years)','Residual Value per Unit','Project Allocation (%)','Purchase Reference','Line Reference'],
 ['Asset Required Title','QTY','From Date','To Date','Monthly Rate','Days per Monthly Rate',...purchaseCommon],
 ['Item Title','Date','QTY','UOM','Unit Rate',...purchaseCommon],
 ['Item Title','Date','QTY','UOM','Unit Rate',...purchaseCommon],
 ['Item Title','Date','QTY','UOM','Unit Rate',...purchaseCommon],
 ['Asset Required Title','Date','QTY','UNIT VALUE','Purchase Reference',...purchaseCommon],
 ['Item Title','Date','QTY','UOM','Unit Rate',...purchaseCommon],
 ['Invoice Reference','Date','Invoice Type','Contract Percentage (%)','Amount Excl. VAT (SAR)','Collection Days']
];
const combinedAssetName='3- PEG Assets & Purchases';
const combinedAssetHeaders=['Asset Type','Asset Required Title','QTY','Unit Asset Value','Useful Life (Years)','Residual Value per Unit','From Date','To Date','Project Allocation (%)','Purchase Date','Purchase Reference',...purchaseCommon];
const newNames={0:'Manpower & Labor',1:'Transportation & Logistics',4:'Materials & Components',3:'Rented Equipment',8:'Maintenance & Consumables'};
const extraItems=(BC?.items||[]).filter(x=>x.key.startsWith('custom_quantity_')&&x.label!=='Transportation & Logistics'||['contract','administrative'].includes(x.key));
const extraSheets=extraItems.map(x=>x.sheet);
const recognizedNames=[...names,...Object.values(newNames),...extraSheets];
const benchmarkKey=label=>BC?.byName.get(label)?.key;
const norm=v=>String(v??'').trim().replace(/\s+/g,' ').toLowerCase(),txt=v=>String(v??'').trim(),present=v=>v!==''&&v!==null&&v!==undefined;
function num(v,label,{optional=false,integer=false,max=1e12,min=0}={}){
 if(!present(v)){if(optional)return null;throw Error(label+' is required');}
 const n=typeof v==='number'?v:Number(String(v).trim());
 if(!Number.isFinite(n)||n<min||n>max||integer&&!Number.isSafeInteger(n))throw Error('Invalid '+label);
 return n;
}
const money=v=>{const c=Math.round((v+Number.EPSILON)*100);if(!Number.isSafeInteger(c)||c<0)throw Error('Amount outside supported range');return c;};
function date(v,label,optional=false){
 if(!present(v)){if(optional)return '';throw Error(label+' is required');}
 const d=v instanceof Date?v.toISOString().slice(0,10):txt(v);
 if(!/^\d{4}-\d{2}-\d{2}$/.test(d)||!Number.isFinite(Date.parse(d))||new Date(Date.parse(d)).toISOString().slice(0,10)!==d)throw Error('Invalid '+label+' (use Excel date or YYYY-MM-DD)');
 return d;
}
const add=(d,k)=>new Date(Date.parse(d)+k*DAY).toISOString().slice(0,10);
function paymentDate(r,costDate){if(r.kind==='labor'&&r.constructionLaborVersion===2)return costDate;return r.constructionPaymentVersion===2?add(costDate,num(r.paymentDays??0,'payment days',{integer:true,max:3650})):r.due||add(costDate,r.paymentDays||0);}
function paymentDateLabel(r){try{const a=date(r.start||r.date,'cost date',true),b=date(r.end||r.date||r.start,'cost end',true);if(!a||!b)return '—';const from=paymentDate(r,a),to=paymentDate(r,b);return from===to?from:from+' – '+to;}catch{return '—';}}
const days=(a,b)=>{let n=(Date.parse(b)-Date.parse(a))/DAY+1;if(!Number.isInteger(n)||n<1||n>36600)throw Error('Invalid or excessive date range');return n;};
const pct=(v,label,defaultVal=0)=>present(v)?num(v,label,{max:100}):defaultVal;
const pos=(v,label,opts={})=>num(v,label,{min:0.00000001,...opts});
function choice(v,label,values,def){const x=present(v)?values.find(x=>norm(x)===norm(v)):def;if(!x)throw Error('Invalid '+label+'; select '+values.join(' / '));return x;}
function value(cell){const v=cell.value;if(v&&typeof v==='object'&&!(v instanceof Date)){
 if(v.formula||v.sharedFormula){const f=String(v.formula||'');if(/\[\d+\][^!]*!|\[[^\]]+\.(?:xlsx?|xlsm|csv)\]|https?:|\b(?:WEBSERVICE|HYPERLINK|DDE)\s*\(/i.test(f))throw Error('External formulas are not allowed');if(!present(v.result))throw Error('Formula has no saved value; recalculate and save the workbook');return v.result;}
 if(v.richText)return v.richText.map(x=>x.text).join('');
 if(v.error)throw Error('Excel cell contains '+v.error);
 if(v.text&&v.hyperlink)return v.text;
 throw Error('Unsupported Excel cell type');}
 return v;
}
function table(ws, marker, fn, errors){
 let headerRow=0, map=new Map();
 for(let r=1;r<=Math.min(ws.rowCount,12);r++){const row=ws.getRow(r),m=new Map();row.eachCell({includeEmpty:false},(c,j)=>m.set(norm(c.text),j));if(m.has(norm(marker))){headerRow=r;map=m;break;}}
 if(!headerRow){errors.push(ws.name+': heading '+marker+' not found');return;}
 const col=(...aliases)=>aliases.map(x=>map.get(norm(x))).find(Boolean);
 for(let r=headerRow+1;r<=Math.min(ws.rowCount,2000);r++){
  const row=ws.getRow(r),raw=row.getCell(col(marker)).value;
  if(!present(raw)||norm(raw)==='total'||/^subtotal\b/i.test(txt(raw)))continue;
  const read=(...aliases)=>{const idx=col(...aliases);return idx?value(row.getCell(idx)):null;};read.has=heading=>!!col(heading);
  try{fn(read,row,r,col);}catch(e){errors.push(ws.name+' row '+r+': '+e.message);}
 }
}
function parse(wb,options={}){
 const result={version:1,costs:[],purchases:[],revenue:[],pricingReference:[],warnings:[],errors:[],sourceRef:'',sourceRevenue:null};
 const e=result.errors,w=result.warnings,seen=new Set(),references=new Set();
 const sheet=i=>{const matches=wb.worksheets.filter(s=>norm(s.name)===norm(names[i])||newNames[i]&&norm(s.name)===norm(newNames[i]));if(matches.length>1)e.push('Use only one worksheet for '+(newNames[i]||names[i]));return matches[0];};
 const combinedAssets=wb.worksheets.find(s=>norm(s.name)===norm(combinedAssetName));
 if(combinedAssets&&(sheet(2)||sheet(7)))e.push('Use the combined PEG Assets & Purchases worksheet or the two legacy sheets, not both.');
 const info=wb.worksheets.find(s=>norm(s.name)==='budget summary'||norm(s.name)==='budget summery');
 if(info){for(let r=1;r<=30;r++){const a=info.getRow(r); if(norm(a.getCell(3).text)==='purchase order no.')result.sourceRef=txt(a.getCell(5).text);if(norm(a.getCell(1).text)==='budget reference')result.sourceRef=txt(a.getCell(2).text);if(norm(a.getCell(1).text)==='expected revenue')try{result.sourceRevenue=num(value(a.getCell(2)),'Expected revenue');}catch(err){e.push(info.name+': '+err.message);}}}
 const unknown=wb.worksheets.filter(s=>![...recognizedNames,combinedAssetName,'Budget Summary','Budget Summery','Unit Rates','S Curve','Instructions'].some(n=>norm(n)===norm(s.name)));if(unknown.length)e.push('Unrecognized sheets: '+unknown.map(s=>s.name).join(', '));
 const classification=g=>{
  if(options.costCenters===false){if(present(g(CC.heading)))throw Error('This budget uses Main Department Only. Download the matching template or enable sub-departments.');return {};}
  return g.has(CC.heading)?{costCenter:CC.parse(g(CC.heading),{required:true})}:{};
 };
 const timing=g=>({paymentDays:num(g('Payment Days'),'payment days',{optional:true,integer:true,max:3650})??0,constructionPaymentVersion:2});
 function reference(g,i,r){const ref=txt(g('Line Reference'))||('RAW-'+(i+1)+'-'+String(r).padStart(4,'0'));const key=i+':'+norm(ref);if(references.has(key))throw Error('Duplicate Line Reference '+ref+' within this worksheet');references.add(key);return ref;}
 function push(kind,element,g,r,i,row,col){
  const z={mode:'Detailed',kind,costElement:element,lineRef:reference(g,i,r),...classification(g),...(kind==='labor'?{}:timing(g)),...row};
  const from=z.start||z.date,to=z.end||z.date;const sheetLabel=names[i]||extraItems[i-10]?.sheet||element;
  if(z.due&&z.due<from)w.push(sheetLabel+' row '+r+': expected payment precedes cost date (prepayment).');
  if(options.start&&from<options.start||options.end&&to>options.end)w.push(sheetLabel+' row '+r+': cost date outside project period; confirm the original date.');
  if(kind===BC?.byName.get('Administrative Salaries')?.key){if(pct(g('Purchase VAT (%)'),'purchase VAT',0)!==0)throw Error('Administrative salaries do not carry purchase VAT');z.purchaseVatRate=0;}else if(kind!=='labor'&&kind!=='assets')z.purchaseVatRate=pct(g('Purchase VAT (%)'),'purchase VAT',BC?.group(kind)==='overhead'?0:DEFAULT_PURCHASE_VAT);
  const sign=JSON.stringify([kind,element,z.job||z.item,from,to,z.qty,z.rate,z.laborRate,z.workers,z.cost,z.monthly]);if(seen.has(sign)&&!present(g('Line Reference')))throw Error('Duplicate cost row; supply a distinct Line Reference for a genuine second cost');seen.add(sign);
  result.costs.push(z);
  const cached=g('Total Cost','Cost','Rentals Cost','Contribution');if(present(cached)){const actual=amount(z);if(money(Number(cached))!==actual)w.push(sheetLabel+' row '+r+': file total '+Number(cached).toFixed(2)+' differs from recalculated '+(actual/100).toFixed(2)+'.');}
 }
 for(let i=0;i<10;i++){
  if(combinedAssets&&i===7)continue;
  if(combinedAssets&&i===2){
   table(combinedAssets,'Asset Required Title',(g,row,r)=>{
    const type=choice(g('Asset Type'),'asset type',['Existing','New Purchase']),item=txt(g('Asset Required Title')),qty=pos(g('QTY'),'asset quantity',{integer:true,max:1e6}),unitCost=pos(g('Unit Asset Value'),'unit asset value');
    const isNew=type==='New Purchase',start=date(g('From Date'),'project use from date',true),end=date(g('To Date'),'project use to date',true),purchaseDate=date(g('Purchase Date'),'purchase date',!isNew);
    if(!!start!==!!end||!start&&!isNew)throw Error('Enter both project use dates for depreciation');
    if(start)days(start,end);
    if(isNew&&start&&purchaseDate>start)throw Error('Asset use cannot precede purchase');
    if(!isNew&&[g('Purchase Date'),g('Purchase Reference'),g('Payment Days'),g('Purchase VAT (%)')].some(present))throw Error('Existing assets must leave purchase-only fields blank');
    const useRef=reference(g,i,r),ref=isNew?(txt(g('Purchase Reference'))||useRef+'-BUY'):'';
    if(isNew&&result.purchases.some(p=>norm(p.ref)===norm(ref)))throw Error('Duplicate Purchase Reference '+ref);
    // Calculate only after every field for the row is validated, avoiding partial row insertion.
    const life=start?pos(g('Useful Life (Years)'),'useful life',{max:100}):null,residual=start?(num(g('Residual Value per Unit'),'residual value',{optional:true,max:unitCost})??0):null,allocation=start?pct(g('Project Allocation (%)'),'allocation',100):null;
    const center=classification(g);const p=isNew?{...center,ref,item,date:purchaseDate,qty,rate:unitCost,purchaseVatRate:pct(g('Purchase VAT (%)'),'purchase VAT',DEFAULT_PURCHASE_VAT),...timing(g)}:null;
    if(start){const z={...center,mode:'Detailed',kind:'assets',costElement:'PEG Asset Required',lineRef:useRef,item,start,end,date:start,qty,assetUnitCost:unitCost,cost:unitCost*qty,residual:residual*qty,assetResidualUnit:residual,life:life*12,allocation,assetPurchaseRef:ref};amount(z);result.costs.push(z);if(options.start&&start<options.start||options.end&&end>options.end)w.push(combinedAssetName+' row '+r+': cost date outside project period; confirm the original date.');}
    else w.push(combinedAssetName+' row '+r+': purchase has no project use dates; cash-only until usage is defined.');
    if(p)result.purchases.push(p);
   },e);continue;
  }
  const ws=sheet(i);if(!ws){if(i===5&&sheet(8)?.name===newNames[8]||i===6&&wb.worksheets.some(x=>x.name==='Other Direct Costs'))continue;e.push('Missing worksheet '+names[i]);continue;}
  if(i===0)table(ws,'Name/Designation',(g,row,r)=>{
   const start=date(g('From Date'),'from date'),end=date(g('To Date'),'to date');days(start,end);
   const status=choice(g('Status'),'labor status',['Hired','Rental']);
   let loc=norm(g('Location'));loc=loc==='shop'?'Workshop':loc==='shop/site'?'Mixed':loc==='field'||loc==='field-testing'?'Site':g('Location');
   const basis=choice(g('Labor Pay Basis'),'pay basis',['Monthly','Daily'],'Monthly');
   const workers=pos(g('Count'),'worker count',{integer:true,max:1e6});
   const rate=pos(g('Labor Rate (SAR)','Gross Salary'),'labor rate');
   push('labor','Manpower Cost',g,r,i,{job:txt(g('Name/Designation')),shift:choice(g('Shift'),'shift',['Day','Night','Mixed'],'Day'),laborStatus:status,laborClass:choice(g('Category'),'labor category',['Direct','Indirect']),workLocation:choice(loc,'work location',['Workshop','Site','Mixed']),workers,start,end,date:start,laborBasis:basis,laborRate:rate,benefits:pct(g('Benefits (%)'),'benefits',status==='Hired'?80:0),pattern:choice(g('Work Calendar'),'work calendar',['All days','Sun–Thu','Mon–Fri'],'All days'),constructionLaborVersion:2},null);
  },e);
  else if(i===2)table(ws,'Asset Required Title',(g,row,r,col)=>{
   const start=date(g('From Date'),'from date'),end=date(g('To Date'),'to date'),units=pos(g('QTY'),'asset quantity',{integer:true,max:1e6}),unitCost=pos(g('Unit Asset Value','Asset Value'),'asset unit value');
   let life=num(g('Useful Life (Years)'),'useful life',{optional:true,min:0.000001,max:100});
   if(life===null){const idx=col('Contribution');const formula=idx?String(row.getCell(idx).formula||''):'';const match=/\/\(360\*(\d+(?:\.\d+)?)\)/.exec(formula);if(match){life=pos(Number(match[1]),'useful life');w.push(names[i]+' row '+r+': source formula implies '+life+' year useful life; review.');}else throw Error('Useful Life (Years) is required');}
   const residual=num(g('Residual Value per Unit'),'residual value',{optional:true,max:unitCost})??0;
   push('assets','PEG Asset Required',g,r,i,{item:txt(g('Asset Required Title')),start,end,date:start,qty:units,assetUnitCost:unitCost,cost:unitCost*units,residual:residual*units,assetResidualUnit:residual,life:life*12,allocation:pct(g('Project Allocation (%)'),'allocation',100),assetPurchaseRef:txt(g('Purchase Reference'))},col);
  },e);
  else if(i===3)table(ws,'Asset Required Title',(g,row,r)=>{
   const start=date(g('From Date'),'from date'),end=date(g('To Date'),'to date');days(start,end);
   push('equipment','Rental Asset Required',g,r,i,{item:txt(g('Asset Required Title')),start,end,date:start,qty:pos(g('QTY'),'rented quantity'),monthly:pos(g('Monthly Rate'),'monthly rent'),divisor:pos(g('Days per Monthly Rate')??30,'monthly divisor',{max:366})},null);
  },e);
  else if(i===7)table(ws,'Asset Required Title',(g,row,r)=>{
   const ref=txt(g('Purchase Reference'))||reference(g,i,r);if(result.purchases.some(p=>norm(p.ref)===norm(ref)))throw Error('Duplicate Purchase Reference '+ref);
   const p={...classification(g),ref,item:txt(g('Asset Required Title')),date:date(g('Date'),'purchase date'),qty:pos(g('QTY'),'quantity',{integer:true,max:1e6}),rate:pos(g('UNIT VALUE'),'unit value'),purchaseVatRate:pct(g('Purchase VAT (%)'),'purchase VAT',DEFAULT_PURCHASE_VAT),...timing(g)};
   result.purchases.push(p);
  },e);
  else if(i===9){
   const isLegacy=ws.getRow(3).values.some(v=>norm(v)==='item');
   const marker=isLegacy?'Item':'Invoice Reference';table(ws,marker,(g,row,r)=>{
    const ref=txt(g(marker)),kind=isLegacy&&/advance/i.test(ref)?'Advance expected':isLegacy?'Invoice':choice(g('Invoice Type'),'invoice type',['Advance expected','Invoice']);
    const date0=date(g('Date'),'invoice date');
    const percentage=isLegacy?num(g('QTY'),'contract share',{max:1})*100:num(g('Contract Percentage (%)'),'contract percentage',{optional:true,max:100});
    const direct=isLegacy?null:num(g('Amount Excl. VAT (SAR)'),'invoice amount',{optional:true});
    if(percentage===null&&direct===null||percentage!==null&&direct!==null)throw Error('Enter contract percentage OR invoice amount');
    if(result.revenue.some(x=>norm(x.invoice)===norm(ref)))throw Error('Duplicate invoice reference');
    result.revenue.push({invoice:ref,kind,date:date0,billingPercent:percentage,gross:direct,forecastCollectionDays:num(g('Collection Days','Payment Days'),'collection days',{optional:true,integer:true,max:3650})});
   },e);
  }
  else {
   const title=i===1?'Service Title':'Item Title';
   const kind=i===4?'materials':i===5||i===8?'supplies':i===1?(benchmarkKey('Transportation & Logistics')||'services'):(benchmarkKey('Other Direct Costs')||'services'),element=ws.name===names[i]?['','Logistic Cost','','','Material Cost','Tools Cost','Other Cost','','Consumables Cost'][i]:(BC?.label(kind)||ws.name);
   table(ws,title,(g,row,r)=>push(kind,element,g,r,i,{item:txt(g(title)),date:date(g('Date'),'cost date'),qty:pos(g(i===1?'Count':'QTY'),'quantity'),unit:txt(g('UOM'))||'EA',rate:pos(g('Unit Rate'),'unit rate')},null),e);
  }
 }
 if(sheet(6)&&wb.worksheets.some(s=>s.name==='Other Direct Costs'))e.push('Use the legacy Other Cost or Other Direct Costs sheet, not both.');
 if(sheet(5)&&sheet(8)?.name===newNames[8])e.push('Use the legacy Tools/Consumables worksheets or Maintenance & Consumables, not both.');
 for(const [index,x] of extraItems.entries()){
  const ws=wb.worksheets.find(s=>norm(s.name)===norm(x.sheet));if(!ws)continue;
  table(ws,'Item Title',(g,row,r)=>{
   const qty=pos(g('QTY'),'quantity'),rate=pos(g('Unit Rate'),'unit rate'),d=date(g('Date'),'cost date');
   const rowData={item:txt(g('Item Title')),date:d,qty,unit:txt(g('UOM'))||'EA',rate,...(['contract','administrative'].includes(x.key)?{amount:Math.round(qty*rate*100)/100,start:d,end:d}:{})};
   push(x.key,x.label,g,r,10+index,rowData,null);
  },e);
 }
 const pricing=wb.worksheets.find(s=>norm(s.name)==='unit rates');if(pricing){
  let block='',cols={};for(let j=1;j<=Math.min(pricing.rowCount,2000);j++){const row=pricing.getRow(j),a=norm(row.getCell(1).value),b=norm(row.getCell(2).value);
   if(a.includes('butt weld joints pricing')){block='Butt welding';cols={q:7,rate:8,total:9};continue;}
   if(a.includes('socket weld joints pricing')){block='Socket welding';cols={q:4,rate:5,total:6};continue;}
   if(a.includes('flanged joint pricing')){block='Flanged joints';cols={q:7,rate:8,total:9};continue;}
   if(a==='item'&&b==='support type'){block='Supports';cols={q:6,rate:8,total:9};continue;}
   if(!block||!a||a.includes('total')||b.includes('total'))continue;
   if(block!=='Supports'&&!/^\d+$/.test(a)||block==='Supports'&&!/^[a-z0-9-]+$/i.test(a))continue;
   try{const qty=pos(value(row.getCell(cols.q)),'pricing quantity'),rate=pos(value(row.getCell(cols.rate)),'pricing unit rate');result.pricingReference.push({group:block,reference:txt(row.getCell(1).value),description:txt(row.getCell(2).value),qty,rate,amount:money(qty*rate)/100});}catch(err){w.push('Unit Rates row '+j+': '+err.message);}
  }
 }
 if(result.costs.some(x=>x.purchaseVatRate===DEFAULT_PURCHASE_VAT)||result.purchases.some(x=>x.purchaseVatRate===DEFAULT_PURCHASE_VAT))w.push('Purchase costs are excluding VAT. Planning default: 15% purchase VAT, editable per purchase line (including 0%). Salaries, wages and depreciation carry no VAT. VAT is shown separately in expected cash payments.');
 if(options.costCenters!==false&&(result.costs.some(r=>!r.costCenter)||result.purchases.some(r=>!r.costCenter)))w.push('Older workbook: cost lines without a sub-department are shown under Main Department Costs. Assign a sub-department when applicable.');
 w.push('Payment and collection due dates are calculated by the system. Dates from old workbook due-date columns are not imported.');
 if(result.revenue.filter(x=>x.kind==='Advance expected').length>1)e.push('Only one expected advance invoice may be imported');
 if(options.reference&&result.sourceRef&&norm(options.reference)!==norm(result.sourceRef))e.push('Workbook reference does not match the open budget / purchase order');
 if(result.costs.length+result.purchases.length+result.revenue.length>2000)e.push('Workbook exceeds the 2,000 input-row limit');
 for(const z of result.costs.filter(x=>x.kind==='assets'&&x.assetPurchaseRef))if(!result.purchases.some(p=>norm(p.ref)===norm(z.assetPurchaseRef)))e.push('Unknown asset purchase reference '+z.assetPurchaseRef);
 for(const p of result.purchases){const used=result.costs.filter(x=>x.kind==='assets'&&norm(x.assetPurchaseRef)===norm(p.ref));if(used.some(x=>x.start<p.date))e.push('Asset use cannot precede purchase: '+p.ref);if(used.length&&used.some(x=>money(x.assetUnitCost)!==money(p.rate)))e.push('Asset unit value does not reconcile to purchase: '+p.ref);if(!used.length){const match=result.costs.filter(x=>x.kind==='assets'&&!x.assetPurchaseRef&&x.qty===p.qty&&money(x.assetUnitCost)===money(p.rate));if(match.length===1)w.push('Purchase '+p.ref+' has one quantity/value match to asset '+match[0].lineRef+'; confirm linkage and use dates before saving.');else w.push('Purchase '+p.ref+' is cash-only until linked to asset usage and depreciation.');}}
 return result;
}
/* Apply only to an editable estimate. The official PO and actual ledger are never altered. */
function applyBudget(work,parsed,{replace=false,fileName='Workbook',importId,commercial=root.ProjectBudgetCommercial}={}){
 if(work.type!==TYPE)throw Error('This workbook is for Construction & Fabrication only');
 if(parsed.errors.length)throw Error(parsed.errors[0]);
 if(work.costCenterMode==='main'&&[...parsed.costs,...parsed.purchases].some(r=>r.costCenter))throw Error('This budget uses Main Department Only. Download the matching template or enable sub-departments.');
 if(!work.department)throw Error('Select the budget department first');
 if(!commercial||!commercial.enabled(work))throw Error('Complete Budget Information before importing');
 if(!importId)throw Error('Import identifier required');
 const out=structuredClone(work);out.constructionBudgetVersion=1;
 const original=out.data.plan,prior=original.billing||[];
 if(replace){
   // Only previously imported construction rows are replaced. Manual rows remain.
   for(const [key,rows] of Object.entries(original))original[key]=rows.filter(r=>r.constructionImport!==true);
   out.constructionPurchases=(out.constructionPurchases||[]).filter(r=>r.constructionImport!==true);
 }
 // A line number identifies a cost within its own cost element, not across all worksheets.
 // Older/manual lines without an element retain conservative duplicate protection in that category.
 const allRefs=new Map();
 function remember(kind,r){const ref=norm(r.lineRef);if(!ref)return;const key=kind+':'+ref,element=norm(r.costElement);if(!allRefs.has(key))allRefs.set(key,new Set());allRefs.get(key).add(element);}
 for(const [kind,rows] of Object.entries(original))for(const r of rows)remember(kind,r);
 for(const v of parsed.costs){
   CC.validate(v);
   const scope=allRefs.get(v.kind+':'+norm(v.lineRef)),element=norm(v.costElement);
   if(scope&&(scope.has('')||scope.has(element)||!element))throw Error('Existing cost reference '+v.lineRef+' in '+v.costElement+'; use replace previous imported workbook or review the existing row');
   remember(v.kind,v);const r={...v,department:out.department,class:v.kind==='assets'?'Fixed OPEX':'Variable OPEX',constructionLineVersion:1,constructionImport:true,excelImportId:importId,excelImportName:fileName};
   const key=r.kind;delete r.kind;
   if(key==='assets'){r.cost=r.qty*r.assetUnitCost;r.residual=r.qty*r.assetResidualUnit;}
   (original[key]??=[]).push(r);
   if(Array.isArray(out.selectedCostCategories)&&!out.selectedCostCategories.includes(key))out.selectedCostCategories.push(key);
 }
 const purchases=out.constructionPurchases??=[];
 for(const p of parsed.purchases){CC.validate(p);if(purchases.some(x=>norm(x.ref)===norm(p.ref)))throw Error('Existing asset purchase reference '+p.ref);purchases.push({...p,constructionImport:true,excelImportId:importId,excelImportName:fileName});}
 out.constructionPurchases=purchases;
 const warnings=[...parsed.warnings];
 const c=commercial.terms(out),base=c.before;
 if(base===null||base<=0)throw Error('Enter the official contract value');
 if(parsed.sourceRevenue!==null&&money(parsed.sourceRevenue)!==base)warnings.push('Workbook revenue differs from official budget contract value; official value is retained.');
 if(parsed.pricingReference.length){const subtotal=parsed.pricingReference.reduce((s,x)=>s+money(x.amount),0);out.constructionPricingReference={amount:subtotal/100,lines:parsed.pricingReference.length};if(subtotal!==base)warnings.push('Unit Rates reference differs from official contract value; no PO quantities or rates changed.');}
 if(parsed.revenue.length){
  const advance=parsed.revenue.find(r=>r.kind==='Advance expected'),target=c.advanceTarget??commercial.mul(base,c.advance);
  if(!!advance!==(target>0))throw Error('Advance in Revenue must agree with Budget Information');
  if(advance){const val=advance.billingPercent!==null?commercial.mul(base,commercial.percent(advance.billingPercent,'advance percentage')):money(advance.gross);if(val!==target)throw Error('Advance amount in Revenue does not match the contract advance terms');if(out.advanceInvoiceDate&&out.advanceInvoiceDate!==advance.date)throw Error('Advance invoice date in Revenue ('+advance.date+') differs from Budget Information ('+out.advanceInvoiceDate+'). Correct the date in Budget Information or Excel, then reselect the workbook.');out.advanceInvoiceDate=advance.date;}
  const regular=parsed.revenue.filter(x=>x.kind==='Invoice');
  const existing=(original.billing||[]).filter(r=>r.kind==='Invoice');
  if(existing.length)throw Error('Existing expected invoices remain; clear or reconcile them before importing a new revenue schedule');
  const input=regular.map(r=>{
   const isPercent=r.billingPercent!==null,amt=isPercent?commercial.mul(base,commercial.percent(r.billingPercent,'invoice percentage')):money(r.gross);
   if(amt<=0)throw Error('Expected invoice amount must be positive');
   const rr={mode:'Detailed',kind:'Invoice',invoice:r.invoice,date:r.date,invoiceInputMode:isPercent?'Percentage':'Fixed Amount',gross:amt/100,billingPercent:isPercent?r.billingPercent:Math.round(amt/base*10000)/100,constructionForecast:true,constructionImport:true,excelImportId:importId,excelImportName:fileName,...(r.forecastCollectionDays===null?{}:{forecastCollectionDays:r.forecastCollectionDays})};
   return rr;
  });
  const existingAdvance=(original.billing||[]).find(r=>r.kind==='Advance expected');
  if(advance)input.unshift({...existingAdvance,mode:'Detailed',kind:'Advance expected',invoice:advance.invoice,date:advance.date,gross:target/100,constructionImport:true,excelImportId:importId,excelImportName:fileName,forecastCollectionDays:advance.forecastCollectionDays??undefined});
  const prepared=commercial.prepare(out,input,{strict:true});
  original.billing=prepared.rows;out.expectedBillingVersion=1;
  
 }
 return {document:out,warnings};
}
function amounts(r){
 if(r.kind==='labor'){
  if(r.constructionLaborVersion===2){
   if(!['Monthly','Daily'].includes(r.laborBasis))throw Error('Choose Monthly or Daily labor pay basis');
   const nd=days(r.start,r.end),workdays=countWork(r.start,r.end,r.pattern),basis=r.laborBasis==='Monthly'?nd/30:workdays;
   return pos(r.laborRate,'labor rate')*basis*(1+pct(r.benefits,'benefits')/100)*pos(r.workers,'worker count',{integer:true,max:1e6});
  }
  const nd=days(r.start,r.end),chosen=r.days!==''&&present(r.days)?r.days:countWork(r.start,r.end,r.pattern),base=r.laborBasis==='Monthly'?r.laborRate/30*nd:r.laborBasis==='Daily'?r.laborRate*chosen:r.laborRate*pos(r.laborHours,'total hours');
  return base*(1+r.benefits/100)*r.workers+(r.otHours||0)*(r.otRate||0)*r.workers;
 }
 if(r.kind==='equipment')return r.qty*r.monthly/r.divisor*days(r.start,r.end);
 if(r.kind==='assets'){
  let fraction=0;for(let i=0;i<days(r.start,r.end);i++){const d=new Date(Date.parse(add(r.start,i)));fraction+=1/new Date(Date.UTC(d.getUTCFullYear(),d.getUTCMonth()+1,0)).getUTCDate();}
  return (pos(r.cost,'asset cost')-num(r.residual??0,'residual',{max:r.cost}))/pos(r.life,'useful life')*Math.min(r.life,fraction)*pct(r.allocation,'asset allocation',100)/100;
 }
 return pos(r.qty,'quantity')*pos(r.rate,'unit rate');
}
const amount=r=>money(amounts(r));
const purchaseTax=(r,base)=>['labor','assets',BC?.byName.get('Administrative Salaries')?.key].includes(r.kind)||r.nonCash?0:Math.round(base*pct(r.purchaseVatRate,'purchase VAT',r.kind==='legacy'?0:DEFAULT_PURCHASE_VAT)/100);
function countWork(a,b,pattern){let n=0;for(let i=0;i<days(a,b);i++)if(workday(add(a,i),pattern))n++;return n;}
function workday(d,pattern){const n=new Date(Date.parse(d)).getUTCDay();return pattern==='Sun–Thu'?n!==5&&n!==6:pattern==='Mon–Fri'?n!==0&&n!==6:true;}
function datedCosts(r){
 const a=r.start||r.date,b=r.end||r.date,count=days(a,b),total=amount(r),parts=[];
 let remainingLife=r.kind==='assets'?Number(r.life):Infinity;
 for(let i=0;i<count;i++){const d=add(a,i),x=new Date(Date.parse(d));let weight=1;
  if(r.kind==='assets'){weight=Math.min(Math.max(0,remainingLife),1/new Date(Date.UTC(x.getUTCFullYear(),x.getUTCMonth()+1,0)).getUTCDate());remainingLife-=weight;}
  if(r.kind==='labor'&&r.laborBasis==='Daily'&&(r.constructionLaborVersion===2||r.days==='')&&!workday(d,r.pattern))weight=0;
  parts.push({date:d,weight});}
 const sum=parts.reduce((v,p)=>v+p.weight,0);if(!sum){if(total)throw Error('No working dates for '+r.lineRef);return [];}
 let cum=0,last=0;return parts.map(p=>{cum+=p.weight;const next=Math.round(total*cum/sum);const cents=next-last;last=next;return {date:p.date,cents};}).filter(p=>p.cents);
}
function cashEvents(costs,purchases,receipts,{actualPayments=null,targetReduction=null}={}){
 const events=new Map(),put=(date0,key,cents)=>{if(!date0||!cents)return;date(date0,key);const a=events.get(date0)||{cost:0,payment:0,collection:0};a[key]=(a[key]||0)+cents;events.set(date0,a);};
 for(const r of costs){const parts=datedCosts(r),base=parts.reduce((sum,p)=>sum+p.cents,0),tax=purchaseTax(r,base);let cum=0,priorTax=0;for(const p of parts){put(p.date,'cost',p.cents);if(actualPayments===null&&r.kind!=='assets'&&!r.nonCash){cum+=p.cents;const nextTax=base?Math.round(tax*cum/base):0,vat=nextTax-priorTax;priorTax=nextTax;const due=paymentDate(r,p.date);const pct=targetReduction===null?0:Number(targetReduction(r,p.date)||0);if(!Number.isFinite(pct)||pct<0||pct>100)throw Error('Invalid approved target reduction');const paymentBase=Math.round(p.cents*(1-pct/100)),paymentVat=Math.round(vat*(1-pct/100));put(due,'payment',paymentBase+paymentVat);put(due,'purchaseVat',paymentVat);}}}
 if(actualPayments===null)for(const p of purchases){const base=money(p.qty*p.rate),tax=purchaseTax(p,base),due=paymentDate(p,p.date);put(due,'payment',base+tax);put(due,'purchaseVat',tax);}else for(const p of actualPayments)put(p.date,'payment',money(p.amount));
 for(const p of receipts)put(p.date,'collection',money(p.amount));
 return events;
}
function cashPeriods(events,{start='',end='',frequency='weekly'}={}){
 const dates=[...events.keys(),start,end].filter(Boolean).sort();if(!dates.length)return [];
 const origin=dates[0],lastDate=dates.at(-1),rows=[];
 const keys=['cost','payment','collection','purchaseVat'];
 if(frequency==='monthly'){
  const monthOf=d=>d.slice(0,7)+'-01',nextMonth=d=>{const x=new Date(Date.parse(d));x.setUTCMonth(x.getUTCMonth()+1);return x.toISOString().slice(0,10);};
  const index=new Map();for(let m=monthOf(origin);m<=monthOf(lastDate);m=nextMonth(m)){if(rows.length>=1200)throw Error('Schedule exceeds supported range');const to=add(nextMonth(m),-1);index.set(m.slice(0,7),rows.length);rows.push({week:rows.length+1,month:m.slice(0,7),from:m<origin?origin:m,to,...Object.fromEntries(keys.map(k=>[k,0]))});}
  for(const [d,v] of events){const r=rows[index.get(d.slice(0,7))];for(const k of keys)r[k]+=v[k]||0;}
 }else{
  const n=Math.ceil(days(origin,lastDate)/7);if(n>5229)throw Error('Schedule exceeds supported range');
  for(let i=0;i<n;i++)rows.push({week:i+1,from:add(origin,i*7),to:add(origin,i*7+6),cost:0,payment:0,collection:0,purchaseVat:0});
  for(const [d,v] of events){const i=Math.floor((Date.parse(d)-Date.parse(origin))/DAY/7);for(const k of keys)rows[i][k]+=(v[k]||0);}
 }
 let cost=0,payment=0,collection=0,purchaseVat=0;for(const row of rows){cost+=row.cost;payment+=row.payment;collection+=row.collection;purchaseVat+=row.purchaseVat;Object.assign(row,{cumulativeCost:cost,cumulativePayment:payment,cumulativeCollection:collection,cumulativePurchaseVat:purchaseVat,cashBalance:collection-payment});}
 return rows;
}
function weekly(costs,purchases,receipts,{start='',end='',actualPayments=null}={}){return cashPeriods(cashEvents(costs,purchases,receipts,{actualPayments}),{start,end,frequency:'weekly'});}
function build(ExcelJS,ref='',costCenters=true){
 const wb=new ExcelJS.Workbook(),info=wb.addWorksheet('Budget Summary');info.addRows([['Construction & Fabrication — budget input'],['Budget Reference',ref],['Instructions','Use this workbook for Unit Rate or Lump Sum. Contract quantities remain in official PO. Enter cost inputs and expected revenue; do not enter calculated totals. Line Reference must be unique within each worksheet; numbering may restart in another worksheet.'],['PEG Assets & Purchases','Choose Existing or New Purchase. Enter the asset value per unit, quantity, useful life, residual and project use dates for depreciation. For New Purchase enter purchase date (and optional reference, payment terms and VAT); the same row also produces the cash outflow. Existing assets leave purchase fields blank. Rental assets remain separate.'],['Due dates','Enter payment days for purchases and costs. The system calculates expected payment dates from cost dates (zero days when blank), and expected collection dates from each invoice date plus Collection Days if provided (otherwise contract payment terms). Do not enter due dates.'],['Manpower','Monthly rate × calendar days ÷ 30 × workers × (1 + benefits %). Daily rate × working days × workers × (1 + benefits %). Labor cash is dated on the cost date, without purchase VAT.'],['Purchase VAT','Enter pre-tax purchase unit rates. Purchase VAT defaults to 15% if blank; override per line including zero. Salaries, wages and depreciation have no VAT. Purchase VAT is shown separately in expected cash payments.']]);info.getColumn(1).width=28;info.getColumn(2).width=85;info.getColumn(2).alignment={wrapText:true};
 if(costCenters)CC.workbookGuide(info);else info.addRow(['Budget Cost Structure','Main Department Only']);
 for(let i=0;i<names.length;i++){if(i===7||i===5||i===6)continue;const hlist=i===9?headers[i]:[...(costCenters?[CC.heading]:[]),...(i===2?combinedAssetHeaders:headers[i])],ws=wb.addWorksheet(i===2?combinedAssetName:newNames[i]||names[i]);ws.addRow(hlist);ws.getRow(1).font={bold:true,color:{argb:'FFFFFFFF'}};ws.getRow(1).fill={type:'pattern',pattern:'solid',fgColor:{argb:'FF173B5E'}};ws.getRow(1).alignment={wrapText:true,vertical:'middle'};ws.getRow(1).height=32;ws.views=[{state:'frozen',ySplit:1}];hlist.forEach((h,j)=>{const col=ws.getColumn(j+1);col.width=h===CC.heading?47:/Title|Designation/.test(h)?34:Math.max(15,Math.min(23,h.length+3));if(/Date/.test(h))col.numFmt='yyyy-mm-dd';const choices={'Asset Type':['Existing','New Purchase'],'Status':['Hired','Rental'],'Location':['Workshop','Site','Mixed'],'Category':['Direct','Indirect'],'Shift':['Day','Night','Mixed'],'Labor Pay Basis':['Monthly','Daily'],'Work Calendar':['All days','Sun–Thu','Mon–Fri'],'Invoice Type':['Advance expected','Invoice']}[h];if(h===CC.heading)CC.writeValidation(ws,j+1,200);if(choices)for(let r=2;r<=201;r++)ws.getCell(r,j+1).dataValidation={type:'list',allowBlank:true,formulae:['"'+choices.join(',')+'"'],showErrorMessage:true};});}
 for(const x of extraItems){const ws=wb.addWorksheet(x.sheet),hlist=[...(costCenters?[CC.heading]:[]),...headers[4]];ws.addRow(hlist);ws.getRow(1).font={bold:true,color:{argb:'FFFFFFFF'}};ws.getRow(1).fill={type:'pattern',pattern:'solid',fgColor:{argb:'FF173B5E'}};ws.getRow(1).alignment={wrapText:true,vertical:'middle'};ws.getRow(1).height=32;ws.views=[{state:'frozen',ySplit:1}];hlist.forEach((h,j)=>{ws.getColumn(j+1).width=h===CC.heading?47:/Title/.test(h)?34:Math.max(15,Math.min(23,h.length+3));if(/Date/.test(h))ws.getColumn(j+1).numFmt='yyyy-mm-dd';if(h===CC.heading)CC.writeValidation(ws,j+1,200);});}
 return wb;
}
root.ProjectBudgetConstruction=Object.freeze({TYPE,names,recognizedNames,headers,combinedAssetName,combinedAssetHeaders,parse,amount,purchaseTax,DEFAULT_PURCHASE_VAT,paymentDateLabel,datedCosts,cashEvents,cashPeriods,weekly,build,applyBudget});
})(typeof window==='object'?window:globalThis);


