(() => {
function escape(value){return String(value??'').replace(/[&<>"']/g,char=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[char]));}
function money(value){return Number(value||0).toLocaleString('en-US',{minimumFractionDigits:2,maximumFractionDigits:2})+' SAR';}
function fmtReportMoney(value){return value===null||value===undefined||!Number.isFinite(Number(value))?'—':money(Number(value))}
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
function reportChart(report){
 const suppliers=report.suppliers||[],items=report.items||[];
 if(!items.length||!suppliers.length)return '<p>No supplier prices to chart.</p>';
 const palette=['#457bb5','#239180','#8d72b4','#b67d36','#aa6583','#4d909e','#6b7b42','#91746b'];
 const colors=suppliers.map((_,i)=>palette[i%palette.length]);
 const valueFor=offer=>{
  const value=offer.net_unit_price_sar;
  return value!==null&&value!==undefined&&value!==''&&Number.isFinite(Number(value))&&Number(value)>=0?Number(value):null;
 };
 const pricedItems=items.filter(item=>(item.offers||[]).some(offer=>!offer.alternative_description&&valueFor(offer)!==null));
 if(!pricedItems.length)return '<p class="panel-copy">No supplier prices have been saved. Continue editing the draft, enter a unit price, then select Save &amp; Close.</p>';
 const maximum=pricedItems.reduce((highest,item)=>(item.offers||[]).reduce((amount,offer)=>Math.max(amount,offer.alternative_description?0:(valueFor(offer)??0)),highest),0);
 const spacing=34,groupWidth=Math.max(168,suppliers.length*spacing+28);
 const left=66,right=14,top=24,baseline=196,width=left+pricedItems.length*groupWidth+right;
 const labels=pricedItems.map(item=>String(item.description||'Unnamed material').trim()||'Unnamed material');
 const wrapped=labels.map(label=>wrapChartMaterial(label,groupWidth-22));
 const height=baseline+28+Math.max(...wrapped.map(lines=>lines.length))*16;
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
  return bars+'<text x="'+center+'" y="'+(baseline+20)+'" class="chart-material" text-anchor="middle"><title>'+escape(label)+'</title>'+caption+'</text>';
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
 const value=fmtReportMoney(price);
 return note?'<span data-supplier-price-note="'+escape(note)+'" title="'+escape(note)+'">'+value+'</span>':value;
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
function renderAlternativeMatrixRows({item,lowest,suppliers,showHistoricalPrices,reviewColumns,index}){
 return groupAlternativeOffers(item.offers).map(({name,offers},position)=>{
  const bySupplier=new Map(offers.map(o=>[String(o.supplier_id),o]));
  const chosen=offers.some(o=>item.selected_offer_id!=null&&String(o.id??o.offer_id)===String(item.selected_offer_id));
  const cells=suppliers.map(supplier=>{
   const offer=bySupplier.get(String(supplier.id)),price=availablePrice(offer?.net_unit_price_sar);
   return '<td class="num pivot-group-start">'+reportPriceMarkup(price,offer?.price_note)+'</td>'+
    '<td class="num">'+fmtReportMoney(offer?.line_total_sar)+'</td>'+
    '<td class="num">'+reportPriceDeviation(price,lowest)+'</td>'+
    (showHistoricalPrices?'<td class="num" data-alt-history-line="'+index+'" data-net-price="'+(price??'')+'">—</td>':'');
  }).join('');
  const recommended=offers.filter(o=>availablePrice(o.net_unit_price_sar)!=null).sort((a,b)=>Number(a.net_unit_price_sar)-Number(b.net_unit_price_sar))[0];
  const lowestName=recommended?(suppliers.find(s=>String(s.id)===String(recommended.supplier_id))?.name||recommended.supplier_name||'—'):'—';
  return '<tr class="pivot-alternative-row"><th scope="row" class="pivot-item"><span class="pivot-alternative-tag">Alternative '+(position+1)+'</span> <strong>'+escape(name)+'</strong>'+
    '<small>Alternative to '+escape(item.description||item.item_code||'original item')+'</small>'+
    (chosen?'<strong>Selected alternative</strong>':'')+'</th>'+cells+
    '<td class="pivot-lowest-suppliers">'+escape(lowestName)+'</td>'+
    (reviewColumns.length?'<td colspan="'+reviewColumns.length+'" class="pivot-review">Reviewed with the original item</td>':'')+'</tr>';
 }).join('');
}
function renderReportOfferMatrix(suppliers,recs,showHistoricalPrices=true,reviewColumns=[]){
 const title='<h3 id="report-pivot-title" class="report-section-title">Lowest net offer by item</h3>';
 if(!suppliers.length||!recs.length)return title+'<p class="panel-copy">No items or suppliers to compare.</p>';
 const heading=suppliers.map(supplier=>'<th scope="colgroup" colspan="'+(showHistoricalPrices?4:3)+'" class="pivot-supplier pivot-group-start">'+escape(supplier.name)+'</th>').join('');
 const metrics=suppliers.map(()=>'<th scope="col" class="pivot-metric pivot-group-start">Net unit price</th>'+
  '<th scope="col" class="pivot-metric">Net total</th><th scope="col" class="pivot-metric">Δ vs. lowest original</th>'+
  (showHistoricalPrices?'<th scope="col" class="pivot-metric">Δ vs. original history</th>':'')).join('');
 const supplierNames=new Map(suppliers.map(supplier=>[String(supplier.id),supplier.name]));
 const rows=recs.map(({item,offers,best},index)=>{
  const lowest=best?Number(best.net_unit_price_sar):null;
  const lowestNames=best?offers.filter(offer=>Number(offer.net_unit_price_sar)===lowest)
   .map(offer=>supplierNames.get(String(offer.supplier_id))||offer.supplier_name).filter(Boolean):[];
  const lowestCell='<td class="pivot-lowest-suppliers">'+(lowestNames.length?lowestNames.map(escape).join('<br>'):'—')+'</td>';
  const bySupplier=new Map(offers.map(offer=>[String(offer.supplier_id),offer]));
  const cells=suppliers.map(supplier=>{
   const offer=bySupplier.get(String(supplier.id));
   const price=offer?Number(offer.net_unit_price_sar):null;
   const isLowest=price!==null&&price===lowest;
   const emphasis=isLowest?' pivot-best':'';
   return '<td class="num pivot-group-start'+emphasis+'">'+reportPriceMarkup(price,offer?.price_note)+'</td>'+
    '<td class="num'+emphasis+'">'+fmtReportMoney(offer?.line_total_sar)+'</td>'+
    '<td class="num'+emphasis+'">'+reportPriceDeviation(price,lowest)+'</td>'+
    (showHistoricalPrices?'<td class="num" data-history-line="'+index+'" data-net-price="'+(price??'')+'">—</td>':'');
  }).join('');
  const decisions=reviewColumns.map(({stage})=>'<td class="pivot-review" data-review-stage="'+escape(stage)+'"></td>').join('');
  return '<tr data-report-item="'+escape(item.id??item.line_no)+'"><th scope="row" class="pivot-item"><strong>'+
   escape(item.description||item.item_code||'—')+'</strong></th>'+cells+lowestCell+decisions+'</tr>'+
   renderAlternativeMatrixRows({item,lowest,suppliers,showHistoricalPrices,reviewColumns,index});
 }).join('');
 return title+(recs.some(({item})=>(item.offers||[]).some(o=>o.alternative_description))?'<p class="panel-copy">Colored rows are alternatives. Each net price is compared with the lowest current original quote and, where available, the original item’s weighted historical average. Alternatives never change the original-price ranking.</p>':'')+'<div class="table-wrap" role="region" aria-labelledby="report-pivot-title" tabindex="0">'+
  '<table class="report-pivot"><colgroup span="1"></colgroup>'+suppliers.map(()=>'<colgroup span="'+(showHistoricalPrices?4:3)+'"></colgroup>').join('')+
  '<colgroup span="'+(1+reviewColumns.length)+'"></colgroup><thead><tr><th scope="col" rowspan="2" class="pivot-item">Item</th>'+heading+
  '<th scope="col" rowspan="2" class="pivot-lowest-suppliers">Lowest-priced supplier</th>'+
  reviewColumns.map(({label})=>'<th scope="col" rowspan="2" class="pivot-review">'+escape(label)+'</th>').join('')+'</tr><tr>'+metrics+'</tr></thead><tbody>'+rows+'</tbody></table></div>';
}

function markup(report,{showTerms=true,showHistoricalPrices=true,reviewColumns=[]}={}){
 const suppliers=report.suppliers||[],items=report.items||[];
 const alternateCount=items.reduce((n,item)=>n+groupAlternativeOffers(item.offers).length,0);
 const totalOffers=items.reduce((total,item)=>total+rankedReportOffers(item).length,0),totalSlots=items.length*suppliers.length,coverage=totalSlots?Math.round(totalOffers/totalSlots*100):0;
 const recs=items.map(item=>{const offers=rankedReportOffers(item);return {item,offers,best:offers[0]||null}}),lineTotal=recs.reduce((a,x)=>a+(x.best?Number(x.best.line_total_sar||0):0),0);
 return '<div class="report-head"><div class="report-meta"><strong>'+escape(report.comparison_no)+'</strong><br>'+escape(report.comparison_date)+(report.created_by_name?' · Prepared by '+escape(report.created_by_name):'')+'<br>Line items: '+items.length+' · Suppliers: '+suppliers.length+(alternateCount?' · Alternatives: '+alternateCount:'')+'</div><span class="report-status '+escape(report.status)+'">'+escape(report.status)+'</span></div>'+
 '<div class="report-summary"><article><small>Items with an original quote</small><strong>'+recs.filter(x=>x.best).length+' / '+items.length+'</strong></article><article><small>Original quote coverage</small><strong>'+totalOffers+' / '+totalSlots+' · '+coverage+'%</strong></article><article><small>Lowest original-offer total</small><strong>'+fmtReportMoney(lineTotal)+'</strong></article></div>'+
 '<h3 class="report-section-title">Net unit price by material</h3>'+reportChart(report)+
 renderReportOfferMatrix(suppliers,recs,showHistoricalPrices,reviewColumns)+
 (showTerms?'<h3 class="report-section-title">Supplier payment terms</h3><div class="table-wrap"><table><thead><tr><th>Supplier</th><th>Payment terms</th><th>Offers received</th></tr></thead><tbody>'+
 suppliers.map(s=>'<tr><td><strong>'+escape(s.name)+'</strong></td><td>'+escape(s.payment_terms||'Not provided')+'</td><td>'+items.filter(i=>(i.offers||[]).some(o=>String(o.supplier_id)===String(s.id)&&o.net_unit_price_sar!==null&&o.net_unit_price_sar!==undefined)).length+' / '+items.length+'</td></tr>').join('')+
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
function comparisonHistoryRow(item,historyByItem,loadFailed){
 const code=tenderHistoryCode(item.item_code);
 const units=historyByItem.get(code);
 const average=units?.get(tenderHistoryUnit(item.unit))?.average_unit_price;
 const lowest=units?.get(tenderHistoryUnit(item.unit))?.lowest_unit_price;
 const previous=lowest!=null&&Number.isFinite(Number(lowest))?Number(lowest):null;
 const historicalAverage=average!=null&&Number.isFinite(Number(average))?Number(average):null;
 const best=rankedReportOffers(item)[0];
 const current=best?Number(best.net_unit_price_sar):null;
 const change=previous>0&&current!==null
  ? (current>previous?'+':'')+reportPriceDeviation(current,previous)
  : null;
 const note=loadFailed?'History could not be loaded'
  : !code?'Item code missing'
  : !tenderHistoryUnit(item.unit)?'Unit of measure missing'
  : previous===null?(units?'History uses a different unit':'No accessible SAR purchase history')
  : current===null?'No current supplier quote'
  : previous<=0?'Historical average is zero'
  : '';
 return {previous,historicalAverage,current,change,note,alert:historicalPriceVariance(current,previous)};
}
async function renderHistoricalPriceMovement(items,loadRows){
 const heading='<h3 class="report-section-title" id="report-history-title">Historical price movement</h3>';
 const historyByItem=new Map();
 let loadFailed=false;
 try{
  for(const row of await loadRows(items)){
   const code=tenderHistoryCode(row.item_code);
   if(!historyByItem.has(code))historyByItem.set(code,new Map());
   historyByItem.get(code).set(tenderHistoryUnit(row.unit_key),row);
  }
 }catch{loadFailed=true;}
 const lines=items.map(item=>comparisonHistoryRow(item,historyByItem,loadFailed));
 const body=items.map((item,index)=>{
  const {previous,historicalAverage,current,change,note,alert}=lines[index];
  return '<tr><th scope="row">'+escape(item.description||item.item_code||'—')+
   '</th><td class="num">'+fmtReportMoney(historicalAverage)+'</td><td class="num">'+fmtReportMoney(previous)+'</td><td class="num">'+fmtReportMoney(current)+'</td><td class="num">'+
   (change?(historicalPriceBadge(alert)||escape(change)):escape(note))+'</td></tr>';
 }).join('');
 return {lines,markup:heading+
  '<p class="panel-copy">Changes compare the lowest current quote with the lowest recorded SAR purchase for the same item code and unit. Changes over 20% are highlighted.</p>'+
  '<div class="table-wrap"><table aria-labelledby="report-history-title"><thead><tr><th>Item</th><th>Historical weighted average</th><th>Lowest historical unit price</th><th>Lowest tender net unit price</th><th>Change vs. history / Status</th></tr></thead><tbody>'+body+'</tbody></table></div>'};
}
function applyHistory(host,lines){
 for(const cell of host.querySelectorAll('[data-history-line]')){
  const baseline=lines[Number(cell.dataset.historyLine)]?.previous;
  const net=cell.dataset.netPrice;
  cell.textContent=baseline>0&&net!==''?reportPriceDeviation(Number(net),baseline):'—';
 }
 for(const cell of host.querySelectorAll('[data-alt-history-line]')){
  const average=lines[Number(cell.dataset.altHistoryLine)]?.historicalAverage;
  const net=cell.dataset.netPrice;
  if(average>0&&net!==''){
   cell.textContent=reportPriceDeviation(Number(net),average);
   cell.title='Compared with the original item’s weighted historical average: '+fmtReportMoney(average);
  }else cell.textContent='—';
 }
}
globalThis.SupplierComparisonReport={markup,hydratePriceNotes,renderHistoricalPriceMovement,loadComparisonHistoricalPrices,applyHistory,fmtReportMoney,rankedReportOffers,historicalPriceVariance,historicalPriceBadge,reportPriceDeviation,groupAlternativeOffers};
})();
