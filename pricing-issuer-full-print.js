/* This optional internal printout is never mounted in the issuer workspace. */
(() => {
 'use strict';
 function element(tag,value){
  const el=document.createElement(tag);
  if(value!=null)el.textContent=String(value);
  return el;
 }
 function table(headings,rows){
  const result=element('table'),head=result.createTHead().insertRow(),body=result.createTBody();
  for(const name of headings){const th=element('th',name);th.scope='col';head.append(th);}
  for(const row of rows){const tr=body.insertRow();for(const value of row)tr.append(element('td',value??'—'));}
  return result;
 }
 const statuses={issue:'Approved · Awaiting issuance',completed:'Issued',cancelled:'Cancelled',creator:'Returned to creator',
  finance:'Finance approval',purchasing:'Purchasing review',project:'Project Manager review'};
 const currency=new Intl.NumberFormat('en-US',{minimumFractionDigits:2,maximumFractionDigits:2});
 const money=v=>v==null||v===''||!Number.isFinite(Number(v))?'—':currency.format(Number(v));
 const itemName=i=>[i.item_code,i.description].filter(Boolean).join(' · ');
 function printOptions(payload){
  if(!payload?.report||!Array.isArray(payload.report.items)||!Array.isArray(payload.summary))throw Error('The full comparison printout is unavailable.');
  const {report,summary}=payload;
  const comparison=element('div');
  comparison.innerHTML=SupplierComparisonReport.markup(report,{idPrefix:'po-full-print',showTerms:true});
  const statusesTable=element('div');
  statusesTable.append(table(['Line','Original item','Quantity','Status'],report.items.map(i=>[
   i.line_no,itemName(i),i.quantity+' '+(i.unit||''),statuses[i.stage]||'Not routed'
  ])));
  const notes=report.items.flatMap(i=>(i.offers||[]).filter(o=>String(o.price_note??'').trim()).map(o=>[
   i.line_no,(report.suppliers||[]).find(s=>String(s.id)===String(o.supplier_id))?.name,
   o.alternative_description||'Original',o.price_note
  ]));
  const quoteNotes=element('div');
  if(notes.length)quoteNotes.append(table(['Line','Supplier','Specification','Price note'],notes));
  const totals=element('div');
  totals.append(table(['Line','Approved item','Supplier','Quantity','Net unit / SAR','Discount / SAR','Net total / SAR','Status','Vendor PO reference'],
   summary.map(i=>[i.line_no,i.alternative_description?'Alternative: '+i.alternative_description:itemName(i),i.supplier,
    i.quantity+' '+(i.unit||''),money(i.unit_price_sar),money(i.discount_sar),money(i.total_sar),statuses[i.stage],i.po_reference])));
  const cents=rows=>rows.every(i=>i.total_sar!=null&&i.total_sar!==''&&Number.isFinite(Number(i.total_sar)))
   ?rows.reduce((sum,i)=>sum+Math.round(Number(i.total_sar)*100),0)/100:null;
  const bySupplier=new Map();
  for(const row of summary){
   const group=bySupplier.get(row.supplier)||[];group.push(row);bySupplier.set(row.supplier,group);
  }
  const totalRow=(label,rows)=>[label,money(cents(rows.filter(x=>x.stage==='issue'))),money(cents(rows.filter(x=>x.stage==='completed'))),money(cents(rows))];
  totals.append(table(['Approved supplier','Awaiting issuance / SAR','Issued / SAR','Approved total / SAR'],
   [...[...bySupplier].map(([name,rows])=>totalRow(name,rows)),totalRow('Grand total',summary)]));
  return {title:'Full Supplier Comparison · Internal PO File',
   meta:[report.comparison_no,'Internal use only · Do not share with suppliers.'],
   sections:[{source:comparison},{source:statusesTable,heading:'Comparison Line Status'},
    ...(notes.length?[{source:quoteNotes,heading:'Quoted Price Notes'}]:[]),
    {source:totals,heading:'Approved Items and Vendor PO Summary'}]};
 }
 async function print({rpc,line}){
  if(!line||!['issue','completed'].includes(line.stage))throw Error('Select an authorized Vendor PO line.');
  const owner=line.finance_role_mode===true?line.role_owner_id:null;
  if(line.finance_role_mode===true&&!owner)throw Error('An eligible issuer is required for this printout.');
  const payload=await rpc('issuer_full_print',{p_item_id:line.item_id,p_version:line.version,p_role_owner:owner});
  ProcurementReportPrint.print(printOptions(payload));
 }
 globalThis.PricingIssuerFullPrint=Object.freeze({print,printOptions});
})();
