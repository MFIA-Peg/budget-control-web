(() => {
function escape(value){return String(value??'').replace(/[&<>"']/g,char=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[char]));}
function money(value){return Number(value||0).toLocaleString('en-US',{minimumFractionDigits:2,maximumFractionDigits:2})+' SAR';}
function fmtReportMoney(value){return value===null||value===undefined||!Number.isFinite(Number(value))?'—':money(Number(value))}
const priceAmount=new Intl.NumberFormat('en-US',{useGrouping:false,minimumFractionDigits:2,maximumFractionDigits:2});
function fmtReportAmount(value){return value===null||value===undefined||value===''||!Number.isFinite(Number(value))?'—':priceAmount.format(Number(value));}
function wrapChartMaterial(label,maxWidth){
 const canvas=document.createElement('canvas');
 const context=canvas.getContext('2d');
 if(context)context.font='600 12px system-ui';
 const width=text=>context?context.measureText(text).width:[...text].length*7;
 const lines=[];
 let line='';
 for(const word of label.trim().split(/\s+/)){
  if(!word)continue;
  const next=line?line+' '+word:word;
  if(width(next)<=maxWidth){line=next;continue;}
  if(line){lines.push(line);line='';}
  for(const char of word){
   if(line&&width(line+char)>maxWidth){lines.push(line);line='';}
   line+=char;
  }
 }
 if(line)lines.push(line);
 return lines;
}
function reportChart(report,preview=false){
 const suppliers=report.suppliers||[],items=report.items||[];
 if(!items.length||!suppliers.length)return '<p>No supplier prices to chart.</p>';
 const palette=['#457bb5','#239180','#8d72b4','#b67d36','#aa6583','#4d909e','#6b7b42','#91746b'];
 const colors=suppliers.map((_,i)=>palette[i%palette.length]);
 const valueFor=offer=>{
  const value=offer.net_unit_price_sar;
  return value!==null&&value!==undefined&&value!==''&&Number.isFinite(Number(value))&&Number(value)>=0?Number(value):null;
 };
 const pricedItems=items.filter(item=>(item.offers||[]).some(offer=>!offer.alternative_description&&valueFor(offer)!==null));
 if(!pricedItems.length&&preview)return '<p class="panel-copy">Enter a valid supplier price to see the chart.</p>';
 if(!pricedItems.length)return '<p class="panel-copy">No supplier prices have been saved. Continue editing the draft, enter a unit price, then select Save &amp; Close.</p>';
 const maximum=pricedItems.reduce((highest,item)=>(item.offers||[]).reduce((amount,offer)=>Math.max(amount,offer.alternative_description?0:(valueFor(offer)??0)),highest),0);
 const spacing=34,groupWidth=Math.max(168,suppliers.length*spacing+28);
 const left=74,right=24,top=24,baseline=196,width=left+pricedItems.length*groupWidth+right;
 const labels=pricedItems.map(item=>String(item.description||'Unnamed material').trim()||'Unnamed material');
 const labelWidth=Math.min(132,groupWidth-30), labelY=baseline+17;
 const wrapped=labels.map(label=>wrapChartMaterial(label,labelWidth));
 const height=labelY+Math.ceil((labelWidth+17*Math.max(...wrapped.map(lines=>lines.length)))*Math.SQRT1_2)+16;
 const rawStep=maximum>0?maximum/4:1;
 const magnitude=10**Math.floor(Math.log10(rawStep));
 const step=Math.max(.01,( [1,2,2.5,5,10].find(scale=>scale>=rawStep/magnitude)||10)*magnitude);
 const ceiling=step*4;
 const y=value=>baseline-value/ceiling*(baseline-top);
 const axisNumber=new Intl.NumberFormat('en',{maximumFractionDigits:2});
 const ticks=Array.from({length:5},(_,i)=>{
  const value=step*i,pos=y(value);
  return '<line class="'+(i?'chart-grid':'chart-baseline')+'" x1="'+left+'" x2="'+(width-right)+'" y1="'+pos+'" y2="'+pos+'"/>'+
    '<text x="'+(left-9)+'" y="'+(pos+4)+'" text-anchor="end" class="chart-axis">'+escape(axisNumber.format(value))+'</text>';
 }).join('');
 const groups=pricedItems.map((item,i)=>{
  const offers=new Map((item.offers||[]).filter(offer=>!offer.alternative_description).map(offer=>[String(offer.supplier_id),valueFor(offer)]));
  const label=labels[i],center=left+(i+.5)*groupWidth;
  const bars=suppliers.map((supplier,j)=>{
   const value=offers.get(String(supplier.id))??null;
   if(value===null)return '';
   const x=center+spacing*(j-(suppliers.length-1)/2),tip=escape(label+' · '+supplier.name+' · '+fmtReportMoney(value));
   const mark=value===0
    ? '<circle cx="'+x+'" cy="'+(baseline-3)+'" r="3" fill="'+colors[j]+'"/>'
    : '<rect x="'+(x-11)+'" y="'+y(value)+'" width="22" height="'+(baseline-y(value))+'" rx="4" fill="'+colors[j]+'"/>';
   return '<g class="chart-series"><title>'+tip+'</title>'+mark+'</g>';
  }).join('');
  const caption=wrapped[i].map((line,n)=>'<tspan x="'+center+'" dy="'+(n?16:0)+'">'+escape(line)+'</tspan>').join('');
  return bars+'<text x="'+center+'" y="'+labelY+'" transform="rotate(-45 '+center+' '+labelY+')" class="chart-material" text-anchor="end"><title>'+escape(label)+'</title>'+caption+'</text>';
 }).join('');
 const legend=suppliers.map((supplier,i)=>'<li><span aria-hidden="true" class="chart-swatch" style="background:'+colors[i]+'"></span>'+escape(supplier.name)+'</li>').join('');
 return '<figure class="comparison-chart"><div class="report-chart-wrap" tabindex="0" role="region" aria-label="Supplier price chart">'+
  '<svg role="img" aria-label="Net unit prices by material and supplier in SAR" viewBox="0 0 '+width+' '+height+'" style="--chart-min-width:'+width+'px">'+ticks+groups+'</svg></div>'+
  '<ul class="chart-legend" aria-label="Suppliers">'+legend+'</ul><figcaption>Net unit price after discount, in SAR. Blank positions have no quote.</figcaption></figure>';
}
function rankedReportOffers(item){
 return (item.offers||[]).filter(offer=>{
  const price=offer.net_unit_price_sar;
  return !offer.alternative_description&&price!=null&&price!==''&&Number.isFinite(Number(price))&&Number(price)>=0;
 }).sort((a,b)=>Number(a.net_unit_price_sar)-Number(b.net_unit_price_sar));
}
function historicalPriceVariance(price,baseline){
 if(price==null||baseline==null||price===''||baseline==='')return null;
 const current=Number(price),past=Number(baseline);
 if(!Number.isFinite(current)||current<0||!Number.isFinite(past)||past<=0)return null;
 const distance=Math.abs(current-past);
 if(distance-past*0.2<=Math.max(current,past)*1e-12)return null;
 const ratio=100*(current-past)/past;
 const formatted=ratio.toFixed(2);
 const delta=(ratio>0?'+':'')+(Math.abs(Number(formatted))===20?ratio.toFixed(4):formatted)+'%';
 return {label:delta+' vs history',title:'Lowest current net unit price differs from its historical benchmark by more than 20%.'};
}
function historicalPriceBadge(alert){
 return alert?'<span class="historical-variance-badge" title="'+escape(alert.title)+'">'+escape(alert.label)+'</span>':'';
}
function reportPriceDeviation(price,baseline){
 if(price===null||baseline===null)return '—';
 if(price===baseline)return '0.00%';
 return baseline>0?(100*(price-baseline)/baseline).toFixed(2)+'%':'—';
}
function reportPriceMarkup(price,note){
 const value=fmtReportAmount(price);
 return price!==null&&String(note??'').trim()?'<span data-supplier-price-note="'+escape(note)+'">'+value+'</span>':value;
}
function hydratePriceNotes(host){
 if(typeof window.SupplierPriceNote?.price!=='function')return;
 for(const target of host.querySelectorAll('[data-supplier-price-note]')){
  const text=target.dataset.supplierPriceNote;
  target.replaceWith(window.SupplierPriceNote.price(target.textContent,text));
 }
}
function groupAlternativeOffers(offers){
 const result=new Map();
 for(const offer of offers||[]){
  const name=String(offer.alternative_description??'').trim();
  if(!name)continue;
  const key=offer.alternative_key?'key:'+offer.alternative_key:'legacy:'+name;
  if(!result.has(key))result.set(key,{name,offers:[]});
  result.get(key).offers.push(offer);
 }
 return [...result.values()];
}
function availablePrice(value){
 return value!=null&&value!==''&&Number.isFinite(Number(value))&&Number(value)>=0?Number(value):null;
}
// Original specifications only: otherwise an alternative could be counted twice.
function supplierTotals(suppliers,items){
 const supplierIds=suppliers.map(({id})=>String(id));
 const basket=items.map(item=>{
  const quotes=new Map();
  for(const offer of rankedReportOffers(item)){
   const id=String(offer.supplier_id),total=availablePrice(offer.line_total_sar);
   if(total!==null&&!quotes.has(id))quotes.set(id,Math.round(total*100));
  }
  return quotes;
 });
 const participating=supplierIds.filter(id=>basket.some(row=>row.has(id)));
 const common=participating.length>1?basket.map(row=>participating.every(id=>row.has(id))):basket.map(()=>false);
 const totals=new Map(supplierIds.map(id=>{
  let shared=0,other=0,commonCount=0,otherCount=0;
  for(const [index,row] of basket.entries()){
   if(!row.has(id))continue;
   if(common[index]){shared+=row.get(id);commonCount++;}
   else{other+=row.get(id);otherCount++;}
  }
  const count=commonCount+otherCount;
  return [id,{total:count?(shared+other)/100:null,commonTotal:commonCount?shared/100:null,
   otherTotal:count?other/100:null,commonCount,otherCount,count,complete:count>0&&count===items.length}];
 }));
 const commonTotals=[...totals.values()].map(row=>row.commonTotal).filter(value=>value!==null);
 const lowestCommon=commonTotals.length?Math.min(...commonTotals):null;
 return {totals,lowestCommon,commonCount:common.filter(Boolean).length};
}
const supplierTotalNote='Common items are the same original specifications quoted by every supplier that submitted at least one original price. Only these subtotals are compared. Each final total also includes that supplier’s other quoted original items. Alternative offers are not counted in these totals.';
function supplierTotalRows(aggregate,itemCount){
 const {totals,lowestCommon,commonCount}=aggregate;
 const summary=[
  {label:'Common items subtotal',count:t=>t.commonTotal===null?'—':t.commonCount+' / '+commonCount,amount:t=>t.commonTotal,compare:true},
  {label:'Non-common items subtotal',count:t=>t.count?t.otherCount:'—',amount:t=>t.otherTotal},
  {label:'Final total · quoted originals',count:t=>t.count+' / '+itemCount,amount:t=>t.total}
 ];
 return summary.map(({label,count,amount,compare})=>({label,cells:new Map([...totals].map(([id,t])=>{
  const value=amount(t);
  const delta=compare&&value!==null&&lowestCommon!==null?Math.round((value-lowestCommon)*100)/100:null;
  return [id,{count:count(t),amount:value,delta,percent:delta===null?null:reportPriceDeviation(value,lowestCommon),best:delta===0}];
 }))}));
}
function blindOfferLabel(index){
 let n=Number(index),label='';
 if(!Number.isSafeInteger(n)||n<1)return 'Hidden offer';
 while(n){n--;label=String.fromCharCode(65+n%26)+label;n=Math.floor(n/26);}
 return 'Offer '+label;
}
function lowestSupplierNames(offers,suppliers){
 const best=offers[0];
 if(!best)return [];
 const names=new Map(suppliers.map(s=>[String(s.id),s.name]));
 return [...new Set(offers.filter(o=>Number(o.net_unit_price_sar)===Number(best.net_unit_price_sar))
  .map(o=>names.get(String(o.supplier_id))).filter(Boolean))];
}
// Preview only. Persisted quotes use the server's monetary values.
function applyQuoteDiscounts({suppliers,items}){
 const byItem=items.map(item=>({...item,offers:(item.offers||[]).map(offer=>({...offer}))}));
 for(const supplier of suppliers){
  const amount=availablePrice(supplier.quote_discount_sar);
  if(!amount)continue;
  const scope=byItem.flatMap(item=>item.offers.filter(offer=>String(offer.supplier_id)===String(supplier.id)&&!offer.alternative_description)
   .map(offer=>({offer,item,amount:availablePrice(offer.line_total_sar)}))).filter(row=>row.amount!==null);
  const cents=scope.map(row=>BigInt(Math.round(row.amount*100)));
  const basis=cents.reduce((sum,n)=>sum+n,0n),target=BigInt(Math.round(amount*100));
  if(!basis||target>basis)continue; // Form validation blocks this invalid quote.
  const shares=cents.map((n,i)=>({i,share:n*target/basis,remainder:n*target%basis}));
  const leftover=target-shares.reduce((sum,item)=>sum+item.share,0n);
  const ranked=shares.slice().sort((a,b)=>a.remainder===b.remainder?a.i-b.i:a.remainder>b.remainder?-1:1);
  for(let i=0;i<Number(leftover);i++)ranked[i].share++;
  for(const row of shares){
   const {offer,item,amount:base}=scope[row.i],net=Number(cents[row.i]-row.share)/100;
   offer.line_total_before_quote_discount=base;
   offer.quote_discount_allocated_sar=Number(row.share)/100;
   offer.quote_discount_mode=supplier.quote_discount_mode;
   offer.line_total_sar=net;
   if(row.share&&Number(item.quantity)>0)offer.net_unit_price_sar=Math.round(net/Number(item.quantity)*1e6)/1e6;
  }
 }
 return {suppliers,items:byItem};
}
function quoteDiscountLineMarkup(offer){
 const total=fmtReportAmount(availablePrice(offer?.line_total_sar));
 const allocated=availablePrice(offer?.quote_discount_allocated_sar);
 if(!allocated)return total;
 const conditional=offer.quote_discount_mode==='full_quote_only'?' · full quote only':'';
 return total+'<small>Quote discount: '+fmtReportAmount(allocated)+conditional+'</small>';
}
function offerMatrixCells(bySupplier,lowest,suppliers){
 return suppliers.map(({id})=>{
  const offer=bySupplier.get(String(id)),price=availablePrice(offer?.net_unit_price_sar);
  const emphasis=price!==null&&price===lowest?' pivot-best':'';
  return '<td class="num pivot-value pivot-group-start'+emphasis+'">'+reportPriceMarkup(price,offer?.price_note)+'</td>'+
   '<td class="num pivot-value'+emphasis+'">'+quoteDiscountLineMarkup(offer)+'</td>'+
   '<td class="num pivot-value'+emphasis+'">'+reportPriceDeviation(price,lowest)+'</td>';
 }).join('');
}
const quantityFormat=new Intl.NumberFormat('en-US',{useGrouping:false,maximumFractionDigits:3});
function formatReportQuantity(value){
 return value==null||value===''||!Number.isFinite(Number(value))?'—':quantityFormat.format(Number(value));
}
function renderReportOfferMatrix(suppliers,recs,idPrefix='report'){
 const pivotId=escape(idPrefix+'-pivot-title');
 const title='<h3 id="'+pivotId+'" class="report-section-title">Lowest net offer by item / SAR</h3>';
 if(!suppliers.length||!recs.length)return title+'<p class="panel-copy">No items or suppliers to compare.</p>';
 const heading=suppliers.map(supplier=>'<th scope="colgroup" colspan="3" class="pivot-supplier pivot-group-start">'+escape(supplier.name)+'</th>').join('');
 const metrics=suppliers.map(()=>'<th scope="col" class="pivot-metric pivot-group-start">Net unit <span class="price-heading-line">price</span></th>'+
  '<th scope="col" class="pivot-metric">Net <span class="price-heading-line">total</span></th><th scope="col" class="pivot-metric">Δ vs. lowest <span class="price-heading-line">original</span></th>').join('');
 const rows=recs.map(({item,offers,best})=>{
  const lowest=best?Number(best.net_unit_price_sar):null;
  const cells=offers=>offerMatrixCells(new Map(offers.map(o=>[String(o.supplier_id),o])),lowest,suppliers);
  const quantity='<td class="num pivot-quantity">'+formatReportQuantity(item.quantity)+'</td>';
  const alternates=groupAlternativeOffers(item.offers).map(({name,offers},position)=>
   '<tr class="pivot-alternative-row"><th scope="row" class="pivot-item"><span class="pivot-alternative-tag">Alternative '+(position+1)+'</span> <strong>'+escape(name)+'</strong>'+
   '<small>Alternative to '+escape(item.description||item.item_code||'original item')+'</small></th>'+quantity+cells(offers)+'</tr>').join('');
  const code=String(item.item_code??'').trim(),name=String(item.description??'').trim();
  const itemLabel=(code&&name&&code!==name?'<span class="pivot-item-code">'+escape(code)+'</span> · ':'')+escape(name||code||'—');
  return '<tr><th scope="row" class="pivot-item"><strong>'+itemLabel+'</strong></th>'+quantity+cells(offers)+'</tr>'+alternates;
 }).join('');
 const footer=supplierTotalRows(supplierTotals(suppliers,recs.map(({item})=>item)),recs.length).map(({label,cells})=>
  '<tr><th scope="row" class="pivot-item">'+escape(label)+'</th><td class="pivot-quantity"></td>'+
  suppliers.map(({id})=>{
   const c=cells.get(String(id)),best=c.best?' pivot-best':'';
   const delta=c.delta===null?'—':(c.delta>0?'+':'')+fmtReportAmount(c.delta)+(c.percent&&c.percent!=='—'?'<small>'+c.percent+'</small>':'');
   return '<td class="num pivot-value pivot-group-start">'+escape(c.count)+'</td>'+
    '<td class="num pivot-value'+best+'"><strong>'+fmtReportAmount(c.amount)+'</strong></td>'+
    '<td class="num pivot-value'+best+'">'+delta+'</td>';
  }).join('')+'</tr>').join('');
 return title+'<p class="panel-copy">'+escape(supplierTotalNote)+'</p>'+
  '<div class="table-wrap" role="region" aria-labelledby="'+pivotId+'" tabindex="0">'+
  '<table class="report-pivot"><colgroup span="2"></colgroup>'+suppliers.map(()=>'<colgroup span="3"></colgroup>').join('')+
  '<thead><tr><th scope="col" rowspan="2" class="pivot-item">Item</th><th scope="col" rowspan="2" class="pivot-quantity">Qty</th>'+heading+'</tr><tr>'+metrics+'</tr></thead><tbody>'+rows+
  '</tbody><tfoot>'+footer+'</tfoot></table></div>';
}

function projectContextDetails(context={}){
 const project=[context?.project_code,context?.project].filter((value,index,all)=>value&&all.indexOf(value)===index).join(' · ');
 return [
  ['Project',project],['Customer',context?.customer],['Department',context?.department],['Client Purchase Request',context?.client_request]
 ].filter(([,value])=>value).map(([label,value])=>label+': '+value).join(' | ');
}
function setProjectContext(host,context){
 const target=host.querySelector('.report-project-context');
 if(!target)return;
 const details=projectContextDetails(context);
 target.textContent=details;
 target.hidden=!details;
}
function markup(report,{showTerms=true,idPrefix='report',preview=false}={}){
 const suppliers=report.suppliers||[],items=report.items||[];
 const alternateCount=items.reduce((n,item)=>n+groupAlternativeOffers(item.offers).length,0);
 const totalOffers=items.reduce((total,item)=>total+rankedReportOffers(item).length,0),totalSlots=items.length*suppliers.length,coverage=totalSlots?Math.round(totalOffers/totalSlots*100):0;
 const recs=items.map(item=>{const offers=rankedReportOffers(item);return {item,offers,best:offers[0]||null}}),quotedTotals=recs.map(x=>availablePrice(x.best?.line_total_sar)).filter(value=>value!==null),lineTotal=quotedTotals.length?quotedTotals.reduce((a,value)=>a+value,0):null;
 return '<div class="report-head"><img class="report-brand-logo" src="./power-energy-logo.png?v=1" width="1374" height="637" alt="Power Energy"><div class="report-meta"><strong>'+escape(report.comparison_no)+'</strong> <span class="report-project-context" '+(projectContextDetails(report.project_context)?'':'hidden')+'>'+escape(projectContextDetails(report.project_context))+'</span><br>'+escape(report.comparison_date)+(report.created_by_name?' · Prepared by '+escape(report.created_by_name):'')+'<br>Line items: '+items.length+' · Suppliers: '+suppliers.length+(alternateCount?' · Alternatives: '+alternateCount:'')+'</div><span class="report-status '+escape(report.status)+'">'+escape(report.status)+'</span></div>'+
 '<div class="report-summary"><article><small>Items with an original quote</small><strong>'+recs.filter(x=>x.best).length+' / '+items.length+'</strong></article><article><small>Original quote coverage</small><strong>'+totalOffers+' / '+totalSlots+' · '+coverage+'%</strong></article><article><small>Lowest original-offer total</small><strong>'+fmtReportMoney(lineTotal)+'</strong></article></div>'+
 '<h3 class="report-section-title">Net unit price by material</h3>'+reportChart(report,preview)+
 renderReportOfferMatrix(suppliers,recs,idPrefix)+
 (showTerms?'<h3 class="report-section-title">Supplier terms</h3><div class="table-wrap"><table><thead><tr><th>Supplier</th><th>Payment terms</th><th>Delivery terms</th><th>Delivery notes</th><th>Offers received</th></tr></thead><tbody>'+
 suppliers.map(s=>'<tr><td><strong>'+escape(s.name)+'</strong></td><td>'+escape(s.payment_terms||'Not provided')+'</td><td>'+escape(s.supply_terms||'Not provided')+'</td><td>'+escape(s.delivery_notes||'—')+'</td><td>'+items.filter(i=>(i.offers||[]).some(o=>String(o.supplier_id)===String(s.id)&&o.net_unit_price_sar!==null&&o.net_unit_price_sar!==undefined)).length+' / '+items.length+'</td></tr>').join('')+
 '</tbody></table></div>':'')+(report.notes?'<h3 class="report-section-title">Notes</h3><p class="report-note">'+escape(report.notes)+'</p>':'');

}
function tenderHistoryCode(value){return String(value??'').trim().toLowerCase();}
function tenderHistoryUnit(value){
 const unit=String(value??'').trim().toLowerCase().replace(/\s+/g,' ');
 return ['pc','pcs','piece','pieces','piece (pc)'].includes(unit)?'piece':unit;
}
async function loadComparisonHistoricalPrices(items,rpc){
 const codes=[...new Set(items.map(item=>tenderHistoryCode(item.item_code)).filter(Boolean))];
 const results=[];
 for(let i=0;i<codes.length;i+=200){
  const rows=await rpc('tender_item_price_history',{p_item_codes:codes.slice(i,i+200)});
  if(!Array.isArray(rows))throw Error('Unexpected historical price response.');
  results.push(...rows);
 }
 return results;
}
function comparisonHistoryRow(item,historyByItem,loadFailed,current){
 const code=tenderHistoryCode(item.item_code);
 const units=historyByItem.get(code);
 const average=units?.get(tenderHistoryUnit(item.unit))?.average_unit_price;
 const lowest=units?.get(tenderHistoryUnit(item.unit))?.lowest_unit_price;
 const previous=lowest!=null&&Number.isFinite(Number(lowest))?Number(lowest):null;
 const historicalAverage=average!=null&&Number.isFinite(Number(average))?Number(average):null;
 const change=previous>0&&current!==null
  ? (current>previous?'+':'')+reportPriceDeviation(current,previous)
  : null;
 const note=loadFailed?'History could not be loaded'
  : !code?'Item code missing'
  : !tenderHistoryUnit(item.unit)?'Unit of measure missing'
  : previous===null?(units?'History uses a different unit':'No accessible SAR purchase history')
  : current===null?'No current supplier quote'
  : previous<=0?'Lowest historical price is zero'
  : '';
 return {previous,historicalAverage,current,change,note,delta:change===null?null:(current-previous)/previous,alert:historicalPriceVariance(current,previous)};
}
async function renderHistoricalPriceMovement(items,loadRows,options={}){
 try{return historicalPriceMovement(items,await loadRows(items),options);}
 catch{return historicalPriceMovement(items,[],{...options,loadFailed:true});}
}
function historicalPriceRows(items,history,{loadFailed=false,suppliers=[]}={}){
 const historyByItem=new Map();
 for(const row of history||[]){
  const code=tenderHistoryCode(row.item_code);
  if(!historyByItem.has(code))historyByItem.set(code,new Map());
  historyByItem.get(code).set(tenderHistoryUnit(row.unit_key),row);
 }
 const makeRow=(item,offers,alternative=null,index=null)=>{
  const current=availablePrice(offers[0]?.net_unit_price_sar);
  return {item,alternative,index,names:lowestSupplierNames(offers,suppliers),
   ...comparisonHistoryRow(item,historyByItem,loadFailed,current)};
 };
 return items.flatMap(item=>[
  makeRow(item,rankedReportOffers(item)),
  ...groupAlternativeOffers(item.offers).map(({name,offers},index)=>makeRow(item,
   offers.filter(offer=>availablePrice(offer.net_unit_price_sar)!==null)
    .sort((a,b)=>Number(a.net_unit_price_sar)-Number(b.net_unit_price_sar)),name,index+1))
 ]);
}
const historicalBenchmarkNote='Each row compares its lowest current net unit price in SAR with the original item’s lowest historical purchase in the same unit. Alternatives use the original item’s history, not their own. Changes over 20% are highlighted.';
function historicalPriceMovement(items,history,{loadFailed=false,idPrefix='report',suppliers=[]}={}){
 const titleId=escape(idPrefix+'-history-title');
 const heading='<h3 class="report-section-title" id="'+titleId+'">Historical price movement / SAR</h3>';
 const rows=historicalPriceRows(items,history,{loadFailed,suppliers});
 const body=rows.map(({item,alternative,index,historicalAverage,current,change,note,alert,names})=>{
  const original=escape(item.description||item.item_code||'—');
  const label=alternative?'<strong>Alternative '+index+': '+escape(alternative)+'</strong><br><small>History reference: '+original+'</small>':original;
  return '<tr'+(alternative?' class="history-alternative-row"':'')+'><th scope="row">'+label+
   '</th><td class="num pivot-value">'+fmtReportAmount(historicalAverage)+'</td><td class="num pivot-value">'+fmtReportAmount(current)+'</td><td>'+escape(names.join(', ')||'—')+'</td><td class="num">'+
   (change?(historicalPriceBadge(alert)||escape(change)):escape(note))+'</td></tr>';
 }).join('');
 return {lines:rows.filter(row=>!row.alternative),rows,markup:heading+
  '<p class="panel-copy">'+escape(historicalBenchmarkNote)+'</p>'+
  '<div class="table-wrap"><table class="price-history-table" aria-labelledby="'+titleId+'"><thead><tr><th>Item</th><th class="pivot-metric">Historical <span class="price-heading-line">weighted avg.</span></th><th class="pivot-metric">Lowest net <span class="price-heading-line">unit price</span></th><th>Lowest-priced supplier</th><th>Change vs. history / Status</th></tr></thead><tbody>'+body+'</tbody></table></div>'};
}
globalThis.SupplierComparisonReport={markup,projectContextDetails,setProjectContext,hydratePriceNotes,applyQuoteDiscounts,quoteDiscountLineMarkup,renderHistoricalPriceMovement,historicalPriceMovement,historicalPriceRows,historicalBenchmarkNote,loadComparisonHistoricalPrices,supplierTotals,supplierTotalRows,supplierTotalNote,lowestSupplierNames,blindOfferLabel,fmtReportMoney,rankedReportOffers,historicalPriceVariance,historicalPriceBadge,reportPriceDeviation,groupAlternativeOffers,fmtReportAmount,formatReportQuantity,reportChart,offerMatrix:(report,idPrefix)=>renderReportOfferMatrix(report.suppliers,report.items.map(item=>{const offers=rankedReportOffers(item);return {item,offers,best:offers[0]||null}}),idPrefix)};
})();
