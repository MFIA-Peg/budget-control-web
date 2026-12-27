/* Expected invoice schedule in the existing budget, never actual invoicing. */
(function(root){'use strict';
const C=root.ProjectBudgetCommercial, ADV='Advance expected', INV='Invoice';
const el=(tag,text,parent)=>{const x=document.createElement(tag);if(text!=null)x.textContent=String(text);if(parent)parent.append(x);return x;};
const num=v=>Number(v||0), fmt=v=>Number(v||0).toLocaleString('en-US',{minimumFractionDigits:2,maximumFractionDigits:2});
const same=(a,b)=>String(a)===String(b), nz=v=>v!==null&&v!==undefined&&String(v).trim()!=='', regular=o=>(o.data.plan.billing||[]).filter(x=>x.kind===INV);
const unitRate=o=>C.pricingMethod(o)==='Unit Rate';
const construction=o=>o.type==='Industrial Construction & Fabrication'&&o.constructionBudgetVersion===1;
function proposed(o,count){
 const advance=o.advanceEnabled==='Yes',min=advance?1:0;
 if(!Number.isInteger(count)||count<min||count>120)throw Error('Enter '+(advance?'1':'0')+'–120 expected invoices, including the advance if applicable.');
 const prior=regular(o), target=count-(advance?1:0), removed=prior.slice(target);
 if(removed.some(r=>num(r.gross)>0||num(r.billingPercent)>0||nz(r.date))&&!confirm('Remove '+removed.length+' expected invoice row(s) from the end of this draft? Actual invoices are not affected.'))return false;
 const keep=prior.slice(0,target),seen=new Set(keep.map(r=>String(r.invoice||'').toLowerCase()));let next=1;
 while(keep.length<target){let ref;do{ref='DRAFT-'+String(next++).padStart(3,'0');}while(seen.has(ref.toLowerCase()));seen.add(ref.toLowerCase());keep.push({mode:'Detailed',kind:INV,invoice:ref,date:'',invoiceInputMode:'Percentage',...(construction(o)?{constructionForecast:true}:{}),billingPercent:'',gross:''});}
 const existing=(o.data.plan.billing||[]).find(r=>r.kind===ADV);if(advance){const t=C.terms(o),amt=(t.advanceTarget??C.mul(t.before||0,t.advance))/100;keep.unshift({...existing,mode:'Detailed',kind:ADV,invoice:existing?.invoice||'DRAFT-ADV',date:o.advanceInvoiceDate||'',gross:amt});}
 o.data.plan.billing=keep;o.expectedBillingVersion=1;return true;
}
function preparePreview(o){
 const rows=o.data.plan.billing||[],t=C.terms(o),contractBase=t.before;
 for(const r of rows){if(r.kind!==INV)continue;
  if(r.invoiceInputMode==='Measured'){const v=C.measuredAmount(o,r,{strict:false});r.gross=v===null?'':v/100;}
  else if(r.invoiceInputMode==='Percentage'){const pct=r.billingPercent;r.gross=nz(pct)?C.mul(t.before||0,C.percent(pct,'Invoice percentage'))/100:'';}
 }
 const regularValue=rows.filter(r=>r.kind===INV).reduce((s,r)=>s+C.money(num(r.gross)),0),adv=t.advanceTarget??C.mul(t.before||0,t.advance),max=t.before-(t.advanceMode==='included'?adv:0),preview=C.prepare(o,rows,{strict:false});
 return {rows:preview.rows,regularValue,advance:adv,max,terms:t,contractBase,unrecovered:preview.unrecovered};
}
function render({host,work,rpc,locked,onRender,onHeader}){
 const pane=el('section',null,host);pane.className='panel expected-billing';el('h2','Expected Billing & Collections',pane);const status=el('p','',pane);status.setAttribute('role','status');let expanded=new Set();
 const actions=el('div',null,pane);actions.className='actions expected-billing-controls';const lab=el('label','Number of expected invoices',actions),count=el('input',null,lab);count.type='number';count.min=work.advanceEnabled==='Yes'?'1':'0';count.max='120';count.step='1';count.value=String(regular(work).length+(work.advanceEnabled==='Yes'?1:0));count.disabled=locked;count.setAttribute('aria-label','Number of expected invoices');
 el('small',construction(work)?'Collection days are forecast-only. Leave blank to use Budget Information.':'Commercial terms are maintained in Budget Information.',actions).className='muted';
 const help=el('p',work.advanceEnabled==='Yes'?'The advance invoice is the first row and is included in the total number of invoices.':'Enter the number of expected invoices. These are draft forecast references, not issued tax invoices.',pane);help.className='muted';
 const tableHost=el('div',null,pane),summaryHost=el('div',null,pane),foot=el('div',null,pane);summaryHost.className='expected-billing-summary';summaryHost.setAttribute('aria-live','polite');foot.className='expected-billing-totals';
 const btn=(parent,label,fn)=>{const b=el('button',label,parent);b.type='button';b.onclick=fn;return b;};
 const resizeNumeric=x=>{if(x.type==='number')x.style.minWidth=Math.max(94,Math.ceil(x.value.length*8.5+44))+'px';};
 const input=(parent,label,type,value,readOnly=false)=>{const x=el('input',null,parent);x.type=type;x.value=value??'';x.setAttribute('aria-label',label);x.disabled=locked||readOnly;if(type==='number'){x.min='0';x.step='any';resizeNumeric(x);x.addEventListener('input',()=>resizeNumeric(x));}return x;};
 const allRows=()=>{const rows=work.data.plan.billing??=[],a=rows.find(x=>x.kind===ADV);if(work.advanceEnabled==='Yes'&&!a&&!locked){try{const t=C.terms(work),amt=(t.advanceTarget??C.mul(t.before||0,t.advance))/100;rows.unshift({mode:'Detailed',kind:ADV,invoice:'DRAFT-ADV',date:work.advanceInvoiceDate||'',gross:amt});}catch{}}return [...rows.filter(r=>r.kind===ADV),...rows.filter(r=>r.kind===INV)];};
 let views=[],footerCells=[],balanceNodes=[];
 function calculate(){
  try{const p=preparePreview(work),by=new Map(p.rows.map(r=>[r.invoice,r])),sum=[0,0,0,0,0,0],missing=[false,false,false,false,false,false];
   for(const v of views){const r=v.row,z=by.get(r.invoice)||r,adv=r.kind===ADV,amount=adv?num(z.gross??p.advance/100):num(r.gross),hold=adv?0:(nz(z.hold)?C.mul(C.money(amount),C.percent(z.hold,'Retention percentage'))/100:0),recovery=adv?0:num(z.advance),net=amount-hold-recovery,vat=nz(z.vatAmount)?num(z.vatAmount)-num(z.advanceVatApplied):null,grand=vat===null?null:net+vat;
    v.pct.value=adv?(p.contractBase?Math.round(amount*1000000/p.contractBase)/100:0):(['Measured','Fixed Amount'].includes(r.invoiceInputMode)?(p.contractBase?Math.round(amount*1000000/p.contractBase)/100:0):v.pct.value);
    resizeNumeric(v.pct);const values=[amount,hold,recovery,net,vat,grand];v.cells.forEach((c,i)=>{if(i===0&&v.amountInput){if(document.activeElement!==v.amountInput)v.amountInput.value=values[i]===null?'':String(values[i]);}else c.textContent=values[i]===null?'—':fmt(values[i]);if(values[i]===null)missing[i]=true;else sum[i]+=C.money(values[i]);});
    if(v.due){const invoiceDate=adv?work.advanceInvoiceDate:r.date;const due=C.dateTerms(work,{...r,date:invoiceDate},adv).due;v.due.textContent=invoiceDate&&due>=invoiceDate?due:'Pending';}if(v.detailTotal)v.detailTotal.textContent='Base invoice value before deductions: '+fmt(amount)+' SAR';if(v.detailTotals)v.detailTotals.forEach((cell,i)=>{const value=[net,vat,grand][i];cell.textContent=value===null?'—':fmt(value)+' SAR';});
   }
   footerCells.forEach((c,i)=>c.textContent=missing[i]?'—':fmt(sum[i]/100));const excess=p.max-p.regularValue;foot.textContent='Regular invoices: '+fmt(p.regularValue/100)+' SAR · Advance invoice: '+fmt(p.advance/100)+' SAR · Remaining regular contract allocation: '+fmt(excess/100)+' SAR';
   status.textContent=excess<0?'Expected regular invoices exceed the contract value.':'';status.className=excess<0?'danger':'muted';
  }catch(e){for(const v of views){if(v.due)v.due.textContent='Pending';v.cells.forEach((c,i)=>{if(i!==0||!v.amountInput)c.textContent='—';});v.detailTotals?.forEach(c=>c.textContent='—');if(v.detailTotal)v.detailTotal.textContent='Base invoice value unavailable';}footerCells.forEach(c=>c.textContent='—');foot.textContent='';status.textContent=e.message;status.className='danger';}
 }
 function renderTable(){
  tableHost.replaceChildren();summaryHost.replaceChildren();views=[];footerCells=[];balanceNodes=[];const wrap=el('div',null,tableHost);wrap.className='cost-scroll expected-billing-scroll';const t=el('table',null,wrap);t.className='cost-entry expected-billing-table';const showDetailColumn=C.measured(work);const headers=['Details','Preliminary invoice no.','Type','Expected invoice date',...(work.paymentBasis==='Milestone date'||work.retentionBasis==='Milestone date'?['Milestone date']:[]),...(construction(work)?['Collection Days']:[]),'Expected collection date','Invoice % of contract','Base invoice value','Retention deduction','Advance recovery','Net before VAT','VAT on net invoice','Grand total incl. VAT'];const h=el('tr',null,el('thead',null,t));headers.forEach((x,i)=>{const th=el('th',x,h);th.scope='col';if(!showDetailColumn&&i===0)th.hidden=true;});const tb=el('tbody',null,t);
  for(const [i,r] of allRows().entries()){const adv=r.kind===ADV,tr=el('tr',null,tb),dd=el('td',null,tr),manualMeasured=!adv&&C.measured(work)&&!(construction(work)&&r.constructionForecast);if(!showDetailColumn)dd.hidden=true;if(manualMeasured)r.invoiceInputMode='Measured';
   if(manualMeasured){const arrow=btn(dd,expanded.has(r)?'▾':'▸',()=>{if(expanded.has(r))expanded.delete(r);else expanded.add(r);renderTable();});arrow.setAttribute('aria-label','Invoice details '+(i+1));arrow.setAttribute('aria-expanded',String(expanded.has(r)));}
   const ref=input(el('td',null,tr),'Preliminary invoice number '+(i+1),'text',r.invoice||'',false);ref.oninput=()=>{work.expectedBillingVersion=1;r.invoice=ref.value;calculate();};el('td',adv?'Advance payment':'Draft',tr);

   const dtCell=el('td',null,tr),date=input(dtCell,'Expected invoice date '+(i+1),'date',adv?work.advanceInvoiceDate:r.date,adv);date.onchange=()=>{work.expectedBillingVersion=1;r.date=date.value;calculate();};
   if(work.paymentBasis==='Milestone date'||work.retentionBasis==='Milestone date'){const field=input(el('td',null,tr),'Milestone date '+(i+1),'date',r.milestone,adv);field.onchange=()=>{r.milestone=field.value;work.expectedBillingVersion=1;calculate();};}
   if(construction(work)){const field=input(el('td',null,tr),'Collection days '+(i+1),'number',r.forecastCollectionDays);field.max='3650';field.step='1';field.placeholder='Contract';field.oninput=()=>{work.expectedBillingVersion=1;if(field.value==='')delete r.forecastCollectionDays;else r.forecastCollectionDays=field.value;calculate();};}
   const due=el('td','Pending',tr);due.className='expected-collection-date';due.setAttribute('aria-label','Expected collection date '+(i+1));
   const pct=input(el('td',null,tr),'Invoice percentage '+(i+1),'number',r.contractBillingPercent??r.billingPercent,adv||r.invoiceInputMode==='Measured');pct.max='100';pct.oninput=()=>{work.expectedBillingVersion=1;r.invoiceInputMode='Percentage';if(construction(work))r.constructionForecast=true;r.billingPercent=pct.value;r.contractBillingPercent=pct.value;calculate();};
   const cells=Array.from({length:6},()=>el('td','—',tr));cells.forEach(c=>c.className='amount');const v={row:r,pct,cells,due};views.push(v);
   if(!adv&&construction(work)&&C.pricingMethod(work)==='Lump Sum'){const amountInput=input(cells[0],'Invoice amount '+(i+1),'number',r.gross);amountInput.oninput=()=>{work.expectedBillingVersion=1;r.constructionForecast=true;r.invoiceInputMode='Fixed Amount';r.gross=amountInput.value;delete r.contractBillingPercent;calculate();};v.amountInput=amountInput;}
   if(manualMeasured&&expanded.has(r)){const detailRow=el('tr',null,tb),d=el('td',null,detailRow);d.colSpan=headers.length;d.className='expected-invoice-detail';el('strong','Estimated billable quantity and rate',d);const grid=el('div',null,d);grid.className='actions';for(const [key,caption,ty] of [['invoiceQty','Expected quantity','number'],['invoiceUnit','Unit','text'],['invoiceRate','Agreed unit price','number'],...(C.pricingMethod(work)==='Mixed'?[['fixedBillingPct','Fixed billing portion (%)','number']]:[])]){const lab=el('label',caption,grid),field=input(lab,caption+' invoice '+(i+1),ty,r[key]);field.oninput=()=>{work.expectedBillingVersion=1;r[key]=field.value;r.invoiceInputMode='Measured';calculate();};}}

  }
  const totals=el('table',null,summaryHost);totals.className='expected-detail-totals expected-overall-totals';totals.setAttribute('aria-label','Total expected invoicing (SAR)');el('caption','Total expected invoicing (SAR)',totals);const totalsBody=el('tbody',null,totals);footerCells=['Base invoice value','Retention deduction','Advance recovery','Net before VAT','VAT','Grand total incl. VAT'].map((label,i)=>{const tr=el('tr',null,totalsBody);if(i===5)tr.className='grand-total';const th=el('th',label,tr);th.scope='row';return el('td','—',tr);});
  calculate();
 }
 let countTimer;const changeCount=()=>{clearTimeout(countTimer);try{if(locked||!pane.isConnected||count.value==='')return;const n=Number(count.value);if(n===allRows().length)return;if(!proposed(work,n)){count.value=String(allRows().length);return;}expanded.clear();renderTable();}catch(e){status.textContent=e.message;count.value=String(allRows().length);}};count.onchange=changeCount;count.oninput=()=>{clearTimeout(countTimer);countTimer=setTimeout(changeCount,350);};
 renderTable();
}
root.ProjectBudgetExpectedBilling=Object.freeze({render,proposed,preparePreview});
})(typeof window==='object'?window:globalThis);
