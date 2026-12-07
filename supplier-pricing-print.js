/* Renders a separate print document from authorized comparison report data. */
(() => {
  'use strict';
  const esc = v => String(v ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
  const num = v => v != null && v !== '' && Number.isFinite(Number(v)) ? Number(v) : null;
  const sar = new Intl.NumberFormat('en-SA', {minimumFractionDigits:2,maximumFractionDigits:2});
  const amount = v => num(v) == null ? '—' : sar.format(num(v));
  const percent = (value, baseline, signed = false) => {
    if (value == null || baseline == null) return '—';
    if (value === baseline) return '0.00%';
    if (baseline <= 0) return '—';
    const pct = 100 * (value - baseline) / baseline;
    return (signed && pct > 0 ? '+' : '') + pct.toFixed(2) + '%';
  };
  function varianceBadge(price,past) {
    if(price==null||past==null||price<0||past<=0||Math.abs(price-past)-past*0.2<=Math.max(price,past)*1e-12)return '';
    const ratio=100*(price-past)/past,formatted=ratio.toFixed(2);
    const delta=(ratio>0?'+':'')+(Math.abs(Number(formatted))===20?ratio.toFixed(4):formatted)+'%';
    return '<small class="variance-alert">'+esc(delta+' vs history')+'</small>';
  }
  const dateTime = new Intl.DateTimeFormat('en-GB', {day:'2-digit',month:'short',year:'numeric',hour:'2-digit',minute:'2-digit',hourCycle:'h23',timeZone:'Asia/Riyadh'});
  const stamp = v => {
    if (!v) return '—';
    const date = new Date(v);
    return Number.isFinite(date.valueOf()) ? dateTime.format(date) + ' AST' : '—';
  };
  const name = v => ({
    draft:'Draft',submitted:'Awaiting Purchasing Review',pending_approval:'Awaiting Finance Approval',
    approved:'Approved',rejected:'Rejected',returned:'Returned for Revision',accepted:'Accepted',
    none:'No Budget Control posting',estimated:'Estimated cost',actual:'Actual cost'
  }[v] || v || '—');
  const text = v => esc(v == null || v === '' ? '—' : v);
  const list = v => Array.isArray(v) ? v : [];
  const div = (label,value) => '<div><dt>'+esc(label)+'</dt><dd>'+text(value)+'</dd></div>';
  const cell = (v,cls='') => '<td'+(cls?' class="'+cls+'"':'')+'>'+text(v)+'</td>';
  const th = (value,cls='') => '<th scope="col"'+(cls?' class="'+cls+'"':'')+'>'+esc(value)+'</th>';
  const section = (heading,body,extra='') => '<section class="'+extra+'"><h2>'+esc(heading)+'</h2>'+body+'</section>';
  const empty = value => '<p class="quiet">'+esc(value)+'</p>';
  const table = (label,cols,rows) => '<table aria-label="'+esc(label)+'"><thead><tr>'+cols.map(v=>th(v)).join('')+'</tr></thead><tbody>'+rows.join('')+'</tbody></table>';
  const codeKey = v => String(v ?? '').trim().toLowerCase();
  const unitKey = v => {const key=codeKey(v).replace(/\s+/g,' ');return ['pc','pcs','piece','pieces','piece (pc)'].includes(key)?'piece':key;};
  const styles = `
    @page {
      size: A4 landscape;
      margin: 11mm 12mm 14mm;
      @bottom-left { content: "POWER ENERGY GULF  |  SUPPLIER PRICING"; color:#475569; font: 8pt Arial,sans-serif; }
      @bottom-right { content: "Page " counter(page) " of " counter(pages); color:#475569; font: 8pt Arial,sans-serif; }
    }
    :root{color:#172536;background:#fff;font:10pt/1.35 Arial,"Noto Sans Arabic",sans-serif}
    *{box-sizing:border-box}
    body{margin:0}
    .sheet{width:100%;margin:auto}
    .masthead{padding:0 0 3mm;border-top:1.6mm solid #102a43;border-bottom:1px solid #9babb9;margin-bottom:4mm}
    .brand{display:flex;justify-content:space-between;gap:8mm;margin-top:3mm;color:#163c61;font-size:9pt;font-weight:bold;letter-spacing:.7pt}
    h1{margin:3mm 0 .8mm;font-size:21pt;color:#142d46;line-height:1.12}
    .subtitle{font-size:11pt;margin:0}
    h2{margin:4mm 0 1.6mm;font-size:12pt;color:#163c61;border-bottom:1px solid #bcc8d4;padding-bottom:1mm;break-after:avoid}
    h3{margin:3mm 0 1.3mm;font-size:10pt;color:#163c61;break-after:avoid}
    p{margin:0 0 2mm}.quiet{color:#4c5d6e;font-size:8.6pt}
    .metadata{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:1.8mm 4mm;margin:0 0 3mm}
    .metadata div{min-width:0}.metadata dt,.metrics small{font-size:8pt;color:#4c5d6e}
    .metadata dd{margin:0;font-weight:bold;overflow-wrap:anywhere}
    .metrics{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:2mm;margin:0 0 2mm}
    .metrics div{border:1px solid #bac9d5;border-left:2px solid #376087;padding:1.7mm 2.8mm}
    .metrics strong{display:block;font-size:12pt;color:#142d46}
    table{width:100%;border-collapse:collapse;table-layout:fixed;margin:1.6mm 0 2mm;font-size:9pt}
    thead{display:table-header-group} tr{break-inside:avoid}
    th,td{border:1px solid #b7c3d0;text-align:left;padding:1.25mm 1.55mm;vertical-align:top;overflow-wrap:anywhere;white-space:pre-wrap}
    thead th{background:#eaf0f6;color:#142d46;font-size:8.4pt}
    .matrix{font-size:8pt}
    .matrix .supplier{text-align:center}
    .matrix .item-col{width:24%}.matrix .lowest-col{width:16%}
    .matrix small{display:block;color:#4c5d6e;font-size:7.8pt}
    .num{text-align:right;font-variant-numeric:tabular-nums}
    .best{font-weight:bold;background:#e9f4ef}
    .variance-alert,.matrix small.variance-alert{display:block;color:#724408;font-weight:bold;font-size:8pt}
    .break{break-before:page}
    .memo{padding:2mm 3mm;border-left:2px solid #446783;white-space:pre-wrap;overflow-wrap:anywhere}
    .preview-only{display:none}
    @media screen{
      body{background:#e5eaf0;padding:16px}
      .sheet{width:min(100%,1100px);background:#fff;padding:24px;box-shadow:0 4px 18px #263e5340}
      .preview-only{display:flex;justify-content:flex-end;margin:0 auto 8px;max-width:1100px}
      .preview-only button{border:0;border-radius:5px;padding:8px 14px;background:#126566;color:#fff;font:inherit;cursor:pointer}
      @media (max-width:620px){body{padding:5px}.sheet{padding:12px}.metadata{grid-template-columns:repeat(2,minmax(0,1fr))}.matrix{font-size:7.5pt}.matrix th,.matrix td{padding:3px}.brand{gap:5px}}
    }
     .print-alternative-row td{background:#fff4d7}
    @media print{
      body{-webkit-print-color-adjust:exact;print-color-adjust:exact}
      .masthead,.metadata,.metrics{break-inside:avoid}
    }
  `;
  function render({report,detail,workflow,history,lookup={},now=new Date()}){
    const suppliers=list(report.suppliers),items=list(report.items);
    const supplierNames=new Map(suppliers.map(s=>[String(s.id),s.name]));
    const historyByItem=new Map(list(history).map(r=>[codeKey(r.item_code)+'|'+unitKey(r.unit_key),r]));
    const records=items.map(item=>{
      const ranked=list(item.offers).filter(o=>!o.alternative_description&&num(o.net_unit_price_sar)!=null&&num(o.net_unit_price_sar)>=0)
        .sort((a,b)=>num(a.net_unit_price_sar)-num(b.net_unit_price_sar));
      const best=ranked[0],lowest=num(best?.net_unit_price_sar);
      const applicable=ranked.filter(o=>num(o.net_unit_price_sar)===lowest);
      const bySupplier=new Map(ranked.map(o=>[String(o.supplier_id),o]));
      const stored=historyByItem.get(codeKey(item.item_code)+'|'+unitKey(item.unit));
      const prior=num(stored?.lowest_unit_price),average=num(stored?.average_unit_price);
      return {item,ranked,bySupplier,best,lowest,prior,average,lowestNames:[...new Set(applicable.map(o=>supplierNames.get(String(o.supplier_id))||o.supplier_name).filter(Boolean))]};
    });
    const quoted=records.filter(r=>r.best).length;
    const offerCount=records.reduce((n,r)=>n+r.ranked.length,0);
    const totals=records.filter(r=>num(r.best?.line_total_sar)!=null);
    const sum=totals.reduce((n,r)=>n+Math.round(num(r.best.line_total_sar)*100),0)/100;
    const coverage=items.length*suppliers.length ? Math.round(100*offerCount/(items.length*suppliers.length))+'%' : '—';
    const metrics='<div class="metrics"><div><small>Items with a quote</small><strong>'+quoted+' / '+items.length+'</strong></div>'+
      '<div><small>Quote coverage</small><strong>'+coverage+'</strong></div>'+
      '<div><small>Lowest quoted line total · indicative only</small><strong>'+(totals.length ? amount(sum)+' SAR' : '—')+'</strong></div></div>';
    const matrices=[];
    for(let offset=0;offset<suppliers.length&&records.length;offset+=3){
      const group=suppliers.slice(offset,offset+3);
      const header=group.map(s=>'<th scope="colgroup" colspan="3" class="supplier">'+text(s.name)+'</th>').join('');
      const metricsCells=group.map(()=>th('Net Unit','num')+th('Net Total','num')+th('Δ vs. Low','num')).join('');
      const rows=records.map(r=>{
        const {item,bySupplier,lowest,lowestNames}=r;
        const selected=list(item.offers).find(o=>item.selected_offer_id!=null&&String(o.id??o.offer_id)===String(item.selected_offer_id))||bySupplier.get(String(item.selected_supplier_id));
        const sub=[item.item_code,[item.quantity,item.unit].filter(v=>v!=null&&v!=='').join(' ')].filter(Boolean).join(' · ');
        const description='<th scope="row"><strong>'+text(item.description||item.item_code)+'</strong>'+
          (sub?'<small>'+esc(sub)+'</small>':'')+
          (selected?'<small>'+esc((report.status==='approved'?'Awarded: ':'Selected: ')+(supplierNames.get(String(selected.supplier_id))||selected.supplier_name||'—')+(selected.alternative_description?' · Alternative: '+selected.alternative_description:''))+'</small>':'')+
          varianceBadge(lowest,r.prior)+'</th>';
        const offers=group.map(s=>{
          const o=bySupplier.get(String(s.id)),price=num(o?.net_unit_price_sar);
          const cls=price!=null&&price===lowest?'num best':'num';
          return cell(amount(price),cls)+cell(amount(o?.line_total_sar),cls)+cell(percent(price,lowest),cls);
        }).join('');
        return '<tr>'+description+offers+'<td>'+ (lowestNames.length?lowestNames.map(esc).join('<br>'):'—')+'</td></tr>';
      }).join('');
      matrices.push(section('Lowest Net Offer by Item'+(suppliers.length>3?' · '+(group.length===1?'Supplier '+(offset+1):'Suppliers '+(offset+1)+'–'+(offset+group.length))+' of '+suppliers.length:''),
        empty('Prices in SAR. Percentage increase and lowest supplier use original offers across all suppliers, excluding alternatives.')+
        '<table class="matrix"><colgroup><col class="item-col"></colgroup>'+group.map(()=>'<colgroup span="3"></colgroup>').join('')+
        '<colgroup><col class="lowest-col"></colgroup><thead><tr><th rowspan="2" scope="col">Item / Quantity</th>'+header+
        '<th rowspan="2" scope="col">Lowest-Priced Supplier</th></tr><tr>'+metricsCells+'</tr></thead><tbody>'+rows+'</tbody></table>',offset?'break':''));
    }
    const supplementalRows=records.flatMap(({item,lowest})=>list(item.offers).filter(offer=>offer.alternative_description||offer.price_note).map(offer=>{
      const variant=!!offer.alternative_description;
      const price=num(offer.net_unit_price_sar);
      return '<tr'+(variant?' class="print-alternative-row"':'')+'>'+cell(item.description||item.item_code)+
        cell(supplierNames.get(String(offer.supplier_id))||offer.supplier_name)+
        cell(variant?'Alternative: '+offer.alternative_description:'Original specification')+
        cell(amount(price),'num')+cell(variant?percent(price,lowest,true):'—','num')+
        cell(offer.price_note)+'</tr>';
    }));
    const supplemental=supplementalRows.length?section('Alternative Offers and Price Notes',
      empty('Alternative prices are benchmarked against the lowest current original quote. A dash indicates no available reference.')+
      table('Alternative Offers and Price Notes',['Original item','Supplier','Offer specification','Net unit (SAR)','Δ vs. original quote','Price note'],supplementalRows)):'';
    const historyRows=records.map(({item,lowest,prior,average})=>
      '<tr><td>'+text(item.description||item.item_code)+varianceBadge(lowest,prior)+'</td>'+cell(amount(average),'num')+cell(amount(prior),'num')+
      cell(amount(lowest),'num')+cell(percent(lowest,prior,true),'num')+'</tr>');
    const historical=section('Historical Price Movement',
      history==null?empty('Historical prices could not be loaded for this copy.'):
      historyRows.length?empty('SAR per unit. The change compares the lowest current original offer with the lowest historical purchase for the same item and unit.')+
        table('Historical Price Movement',['Item','Weighted Historical Average','Lowest Historical Price','Lowest Current Net Unit','Change vs. Lowest History'],historyRows):empty('No items to compare.'));
    const termDetails=list(detail?.suppliers),termsByName=new Map(termDetails.map(s=>[codeKey(s.name),s]));
    const termsById=new Map(termDetails.filter(s=>s.id!=null).map(s=>[String(s.id),s]));
    const termsRows=(suppliers.length?suppliers:termDetails).map(s=>{
      const data=(s.id!=null?termsById.get(String(s.id)):null)||termsByName.get(codeKey(s.name))||s;
      return '<tr>'+cell(s.name)+cell(data.payment_terms||s.payment_terms)+cell(data.supply_terms)+cell(data.delivery_notes)+cell(data.quote_attachment_path?'On file':'—')+'</tr>';
    });
    const terms=section('Commercial Terms',termsRows.length?table('Commercial Terms',['Supplier','Payment Terms','Supply Terms','Delivery Notes','Supplier Quote'],termsRows):empty('No supplier terms recorded.'));
    let approvals='';
    if(workflow||report.review_decision||report.final_decision){
      const stageRows=[];
      const current=(time)=>time&&(!workflow?.submitted_at||new Date(time)>=new Date(workflow.submitted_at));
      if(workflow?.purchasing_decisions||current(report.reviewed_at)){
        stageRows.push('<tr>'+cell('Purchasing review')+cell(workflow?.preliminary_at?'Preliminary Vendor Purchase Order approval':name(report.review_decision))+
          cell(report.reviewed_by_name)+cell(stamp(workflow?.preliminary_at||report.reviewed_at))+cell(workflow?.purchasing_note||report.review_recommendation)+'</tr>');
      }
      if(workflow?.finance_outcome||current(report.final_decided_at)){
        const final=workflow?.finance_outcome||report.final_decision;
        stageRows.push('<tr>'+cell('Finance decision')+cell(workflow?.finance_outcome==='approved'?'Final Vendor Purchase Order approval':name(final))+
          cell(report.final_decided_by_name)+cell(stamp(report.final_decided_at))+cell(workflow?.finance_note||report.final_decision_reason)+'</tr>');
      }
      if(workflow?.po_reference)stageRows.push('<tr>'+cell('Vendor Purchase Order Issuance')+cell('Issued · '+workflow.po_reference)+cell('Purchasing')+cell(stamp(workflow.issued_at))+cell('—')+'</tr>');
      if(stageRows.length)approvals=section('Review and Approval',table('Review and Approval',['Stage','Decision','Decided By','Date / Time','Notes'],stageRows));
      for(const [label,lines] of [['Purchasing Item Decisions',workflow?.purchasing_decisions],['Finance Item Decisions',workflow?.finance_decisions]]){
        if(list(lines).length)approvals+=section(label,table(label,['Line','Item','Decision','Comment'],lines.map(l=>
          '<tr>'+cell(l.line_no)+cell([l.item_code,l.description].filter(Boolean).join(' · '))+cell(name(l.decision))+cell(l.comment)+'</tr>')));
      }
    }
    const heading='Supplier Comparison Report';
    const status=report.is_preliminary?'Preliminary · Not Authorized for Purchase':workflow?.po_reference?'Vendor Purchase Order Issued':workflow?.finance_outcome==='rejected'&&report.status==='returned'?'Rejected by Finance · Returned to Creator':name(report.status);
    const metadata='<dl class="metadata">'+div('Comparison No.',report.comparison_no)+div('Pricing Date',report.comparison_date)+div('Prepared By',report.created_by_name)+div('Status',status)+
      div('Project',lookup.project||report.project_name)+div('Customer',lookup.customer)+div('Department',lookup.department)+div('Client Purchase Request',lookup.order)+
      (detail?.budget_mapping_mode?div('Budget Treatment',name(detail.budget_mapping_mode)):'')+
      (workflow?.submitted_at?div('Sent for Review',stamp(workflow.submitted_at)):'')+'</dl>';
    const tally=matrices.length?matrices.join(''):section('Lowest Net Offer by Item',empty('No items or suppliers to compare.'));
    return '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'+
      '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'">'+
      '<title>'+esc(heading+' · '+(report.comparison_no||''))+'</title><style>'+styles+'</style></head><body>'+
      '<div class="preview-only"><button id="print-copy" type="button">Print / Save as PDF</button></div>'+
      '<main class="sheet"><header class="masthead"><div class="brand"><span>POWER ENERGY GULF</span><span>PROCUREMENT · '+esc(stamp(now))+'</span></div>'+
      '<h1>'+heading+'</h1><p class="subtitle">'+text(report.title||report.comparison_no)+'</p></header>'+
      metadata+metrics+tally+supplemental+historical+terms+approvals+
      (report.notes?section('Comparison Notes','<p class="memo">'+esc(report.notes)+'</p>'):'')+'</main></body></html>';
  }
  globalThis.SupplierPricingPrint = Object.freeze({render});
})();
