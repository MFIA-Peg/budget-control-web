((root)=>{
'use strict';
const currency=n=>Number(n).toLocaleString('en-US',{minimumFractionDigits:2,maximumFractionDigits:2})+' SAR';
const cents=n=>Math.round((Number(n)+Number.EPSILON)*100);
function lowestOriginal(lines,suppliers){
 if(!lines.length)return null;
 const all=lines.map(line=>suppliers.map((s,j)=>{
  const offer=line.offers[j];if(!offer||offer.price===''||offer.price==null)return null;
  const price=Number(offer.price),discount=Number(offer.discount||0),qty=Number(line.qty);
  if(!Number.isFinite(price)||price<0||!Number.isFinite(discount)||discount<0||discount>100||!Number.isFinite(qty)||qty<=0)return null;
  return cents(cents(price*(1-discount/100))/100*qty);
 }));
 const adjusted=all.map(r=>r.slice()),full=[];
 suppliers.forEach((sp,j)=>{
  const values=all.map(r=>r[j]),basis=values.reduce((sum,n)=>sum+(n??0),0),discount=cents(sp.quote_discount_sar||0);
  if(discount<=0||discount>basis||basis===0)return;
  if(sp.quote_discount_mode==='full_quote_only'){if(values.every(n=>n!==null))full.push(basis-discount);return;}
  if(sp.quote_discount_mode!=='proportional')return;
  // Integer-cent distribution, same largest remainder ordering as the persisted quote calculation.
  const total=BigInt(basis),cut=BigInt(discount),parts=values.map((n,i)=>{
   const numerator=BigInt(n??0)*cut;return {i,whole:Number(numerator/total),rem:numerator%total};
  });
  let left=discount-parts.reduce((sum,p)=>sum+p.whole,0);
  for(const p of parts.slice().sort((a,b)=>a.rem===b.rem?a.i-b.i:a.rem>b.rem?-1:1))if(left>0){p.whole++;left--;}
  for(const p of parts)if(values[p.i]!==null)adjusted[p.i][j]=values[p.i]-p.whole;
 });
 const mixed=adjusted.map(r=>r.filter(n=>n!==null));if(mixed.every(r=>r.length))full.push(mixed.reduce((sum,r)=>sum+Math.min(...r),0));
 return full.length?Math.min(...full)/100:null;
}
const statusText={approved:'Approved budget',indicative:'Indicative budget — not approved. Review only; cannot forward to Finance or issue a PO.',no_budget:'No project budget found. Review only; Finance approval and PO issuance are blocked.',ambiguous_budget:'More than one applicable budget. Finance must resolve the scope before approval.',stale_budget:'Budget totals are unavailable or stale. Refresh the budget before financial approval.',invalid_scope:'No matching client purchase order and department.',loading:'Loading budget control…',error:'Budget control unavailable. Refresh before proceeding.'};
function render(host,data,key,lowest,opts={}){
 if(!host)return;host.replaceChildren();
 const state=data?.state||'loading',category=(data?.categories||[]).find(x=>x.key===key),panel=document.createElement('section');panel.className='pricing-budget-control';panel.setAttribute('aria-live','polite');
 const heading=document.createElement('strong');heading.textContent='Budget Control';panel.append(heading);
 const info=document.createElement('p');info.textContent=statusText[state]||statusText.error;info.className=state==='approved'?'pbc-ok':'pbc-warning';panel.append(info);
 if(!category){if((data?.categories||[]).length){const p=document.createElement('p');p.textContent='Select the applicable budget cost element.';panel.append(p);}host.append(panel);return;}
 const heading2=document.createElement('p');heading2.textContent=category.label+' · Before VAT';panel.append(heading2);
 const grid=document.createElement('dl');grid.className='pbc-metrics';
 function metric(label,value){const d=document.createElement('div'),dt=document.createElement('dt'),dd=document.createElement('dd');dt.textContent=label;dd.textContent=value==null?'—':currency(value);d.append(dt,dd);grid.append(d);}
 metric('Budget allocation',category.limit);metric('Other pricing commitments',category.committed);metric('Available for this comparison',category.available);metric('Lowest eligible total',lowest);
 let selected=opts.selected==null?null:Number(opts.selected)+Number(category.current_committed||0);if(selected!==null)metric('Selected + prior approved lines',selected);
 panel.append(grid);
 const over=Math.max(0,lowest==null?0:Number(lowest)-Number(category.available),selected==null?0:selected-Number(category.available));
 if(over>0){const p=document.createElement('p');p.className='pbc-exceeded';p.setAttribute('role','alert');p.textContent='Budget limit exceeded by '+currency(over)+'. '+(state==='approved'?'The authorized Finance Manager may approve with a reason, return or reject.':'Review only until the budget is approved.');panel.append(p);}
 if(lowest==null){const p=document.createElement('p');p.textContent='A comparable total requires at least one eligible offer for every active item.';panel.append(p);}
 const note=document.createElement('small');note.textContent='Pricing commitments only. No purchase order or actual cost is posted to the budget.';panel.append(note);host.append(panel);
}
root.PricingBudgetControl={lowestOriginal,render,statusText};
if(typeof module==='object'&&module.exports)module.exports=root.PricingBudgetControl;
})(globalThis);
