/* Integration with the existing Request Details, costs, and Billing & Collections. */
function rentalPanel() {
  const R=ProjectBudgetRental, actual=page==='actual', p=work.rentalPlan||{}, a=work.rentalActual||{};
  const input=(config,v,attrs='')=>label(config,v,attrs);
  if(actual&&!work.rentalPlan)return '<section class="panel"><h2>Rental actuals</h2><p>Save the rental setup in New Budget → Rental Setup first. Existing cost and invoice entry is unchanged.</p></section>';
  if(!actual) return '<section class="panel"><h2>Rental Setup</h2><p>Choose operation from day one, or a separate setup phase before commissioning. Record each cost in its usual category and select its stage. Costs and invoices stay on this purchase order.</p><div class="grid">'+
    F(['startMode','Start path',R.starts],['setupStart','Setup start','date'],['plannedStart','Planned commissioning / operating start','date'],['end','Operating end','date'],['revenueMode','Billing method',R.modes],['fixed','Monthly fixed fee excl. VAT (SAR)','number'],['rate','Tariff per cubic metre (SAR)','number'],['forecast','Planned monthly output (m³)','number'],...(ProjectBudgetCommercial.enabled(work)?[]:[['days','Collection days after invoice','number']])).map(x=>input(x,p[x[0]]??(x[0]==='days'?0:''))).join('')+
    '</div><p class="muted">No terminal sale proceeds are assumed. Forecast billing uses the full monthly rate for each included month; adjust partial-month invoices in Billing &amp; Collections to match the contract.</p><div class="actions"><button id="rental-billing" type="button">Billing &amp; Collections</button></div></section>';
  const dateFields=input(spec('commissioned','Actual commissioning / operating start','date'),a.commissioned);
  const months=(()=>{try{return R.periods({...p,plannedStart:a.commissioned||p.plannedStart})}catch{return []}})();
  const rows=(a.payments||[]).map((r,i)=>'<tr><th scope="row">'+(i+1)+'</th>'+F(['ref','Payment reference'],['date','Paid date','date'],['phase','Cost stage',p.startMode===R.starts[0]?['Operations']:R.phases],['amount','Cash paid excl. VAT (SAR)','number']).map(f=>'<td>'+input(f,r[f[0]],'data-rental-payment="'+i+'"').replace('<label class="field">'+f[1],'<label class="field"><span class="sr-only">'+esc(f[1])+' · payment '+(i+1)+'</span>')+'</td>').join('')+'<td><button type="button" data-rental-remove="'+i+'">Remove</button></td></tr>').join('');
  return '<section class="panel"><h2>Rental Actuals</h2><p>Record production accepted by the client and cash actually paid. Neither creates an invoice or duplicates recorded costs.</p><div class="grid">'+dateFields+'</div><h3>Accepted production</h3>'+
    (months.length?'<div class="grid">'+months.map(({month:m})=>input(spec(m,'Accepted '+(work.projectLifecycle?.unit||'m³')+' · '+m,'number'),a.output?.[m],'data-rental-month="'+m+'"')).join('')+'</div>':'<p>No operating months are configured.</p>')+
    '</section><section class="panel"><h3>Actual cash payments</h3><p class="muted">Enter only paid amounts. Keep capital purchases separate from accounting depreciation. Exclude VAT to match the collection figures.</p>'+
    (rows?'<div class="cost-scroll" tabindex="0" aria-label="Actual payment lines"><table class="cost-entry"><thead><tr><th>Line</th><th>Payment reference</th><th>Paid date</th><th>Cost stage</th><th>Cash paid excl. VAT (SAR)</th><th>Action</th></tr></thead><tbody>'+rows+'</tbody></table></div>':'<p>No cash payments recorded.</p>')+
    '<div class="actions">'+(LC.enabled(work)?'<button type="button" id="go-phase-payments">Progress &amp; Payments</button>':'<button type="button" id="rental-payment-add">Add cash payment</button>')+'<button type="button" id="rental-billing">Billing &amp; Collections</button></div></section>';
}
function bindRental() {
  const R=ProjectBudgetRental,w=E('workspace');
  E('rental-billing')?.addEventListener('click',()=>go(page,'billing'));E('go-phase-payments')?.addEventListener('click',()=>go(page,'phase-payments'));
  if(page==='plan'){
    const sync=()=>{
      const q=k=>w.querySelector('[data-key="'+k+'"]');
      if(!q('startMode'))return;
      for(const [k,hide] of [['setupStart',q('startMode').value!==R.starts[1]],['fixed',q('revenueMode').value===R.modes[1]],['rate',q('revenueMode').value===R.modes[0]]])q(k).closest('label').style.display=hide?'none':'';
    };
    w.querySelectorAll('.panel [data-key]').forEach(e=>e.oninput=()=>{
      const p=work.rentalPlan??={days:'0'}; p[e.dataset.key]=e.value;
      if(e.dataset.key==='startMode'&&e.value===R.starts[0]){delete p.setupStart;w.querySelector('[data-key="setupStart"]').value='';}
      sync();
    });sync();return;
  }
  if(!work.rentalPlan)return;
  const state=()=>work.rentalActual??={commissioned:'',output:{},payments:[]};
  const start=w.querySelector('[data-key="commissioned"]');
  if(start)start.onchange=()=>{state().commissioned=start.value;render();};
  w.querySelectorAll('[data-rental-month]').forEach(e=>e.oninput=()=>{const a=state();a.output??={};if(e.value==='')delete a.output[e.dataset.rentalMonth];else a.output[e.dataset.rentalMonth]=e.value;});
  w.querySelectorAll('[data-rental-payment]').forEach(e=>e.oninput=()=>{state().payments[e.dataset.rentalPayment][e.dataset.key]=e.value;});
  E('rental-payment-add')?.addEventListener('click',()=>{const a=state();a.payments??=[];if(a.payments.length<300){a.payments.push({phase:'Operations'});render();}});
  w.querySelectorAll('[data-rental-remove]').forEach(e=>e.onclick=()=>{state().payments.splice(Number(e.dataset.rentalRemove),1);render();});
}
function rentalGeneratePanel(){
  if(page!=='plan'||work.type!==ProjectBudgetRental.TYPE||!work.rentalPlan)return '';
  return '<section class="panel"><h3>Rental billing forecast</h3><p class="muted">Build the forecast in this same ledger. Rebuilding replaces only forecast rows previously generated here. Manual invoices are kept; budget rates are reapplied to the forecast ledger. Actual invoices are not changed.</p><div class="grid">'+
    (ProjectBudgetCommercial.enabled(work)?'<p class="muted">Collection, advance and retention dates follow Budget Information.</p>':label(spec('rentalAdvance','Expected advance receipt date','date'),(work.data.plan.billing||[]).find(r=>r.kind===PLAN_ADV)?.due)+
    label(spec('rentalRetention','Expected retention release date','date'),(work.data.plan.billing||[]).find(r=>r.kind==='Invoice'&&r.retentionDue)?.retentionDue))+
    '</div><button type="button" id="generate-rental">Generate rental forecast</button><p id="rental-generator-status" role="status"></p></section>';
}
function bindRentalGenerate(){
  const b=E('generate-rental');if(!b)return;
  b.onclick=()=>{
    const msg=E('rental-generator-status'), R=ProjectBudgetRental;
    try{
      const existing=work.data.plan.billing||[];
      const manual=existing.filter(r=>r.kind==='Invoice'&&!r.rentalForecast);
      const generated=R.invoiceRows(work,primaryRef(work)||work.ref);
      if(!generated.length)throw Error('Enter a monthly fee or forecast output with a positive billable value.');
      if(manual.some(r=>generated.some(g=>g.date.slice(0,7)===(r.date||'').slice(0,7))))throw Error('A manual invoice already exists in a rental billing month. Reconcile that invoice before generating to avoid double counting.');
      if(existing.some(r=>r.rentalForecast)&&!confirm('Replace the existing generated rental forecast? Manual and actual invoices will not change.'))return;
      const advance=E('workspace').querySelector('[data-key="rentalAdvance"]')?.value;
      const retention=E('workspace').querySelector('[data-key="rentalRetention"]')?.value;
      installTerms([...manual,...generated],advance,retention);
      E('rental-generator-status').textContent='Forecast generated. Save to Supabase to keep it.';
    }catch(e){msg.textContent=e.message;}
  };
}
function rentalCashSnapshot(order,range={}){
  const R=ProjectBudgetRental;
  if(order?.type!==R.TYPE||!order.rentalPlan)return null;
  const p=order.rentalPlan,a=order.rentalActual||{}, planned=[],actual=[],expected=[],receipts=[], assets=new Set();
  const plan=costLines(order,'plan').lines;
  const unclassified=plan.filter(x=>!Object.hasOwn(overheadGroups,x.key)&&!x.r.rentalPhase).reduce((v,x)=>v+x.cents,0);
  for(const x of plan){
    if(x.key==='assets'&&x.r.mode==='Detailed'){
      if(!assets.has(x.r)){
        assets.add(x.r);const d=x.r.due||x.r.date;
        if(R.date(d))planned.push({date:d,cents:money(n(x.r.cost))});
      }
    }else if(!Object.hasOwn(overheadGroups,x.key)&&x.cents>0)planned.push({date:x.r.due||x.last,cents:x.cents});
  }
  for(const r of a.payments||[])actual.push({date:r.date,cents:R.cents(r.amount)});
  if(LC.enabled(order)){planned.length=0;for(const r of order.projectLifecycle.payments||[])planned.push({date:r.date,cents:R.cents(r.amount)});for(const r of order.projectLifecycleActual?.payments||[])actual.push({date:r.date,cents:R.cents(r.amount)});}
  const billed=order.data.plan.billing||[], posted=order.data.actual.billing||[];
  let undatedExpected=0;
  const push=(d,v)=>{if(v<=0)return;if(d)expected.push({date:d,cents:v});else undatedExpected+=v;};
  const legacy=billed.some(r=>r.kind==='Retention release');
  for(const r of billed){
    if(r.kind==='Invoice'){push(plannedDate(r),grossC(r)-holdC(r)-money(n(r.advance)));if(!legacy)push(r.retentionDue,holdC(r));}
    else if(r.kind===PLAN_ADV||r.kind==='Retention release')push(plannedDate(r),grossC(r));
  }
  for(const r of posted)if(isCash(r))receipts.push({date:r.date,cents:grossC(r)});
  const {rows,gap,recovery}=R.cashSeries({plannedCosts:planned,actualPayments:actual,expected,receipts,...range});
  const missingAssets=[...assets].filter(r=>!R.date(r.due||r.date)).length;
  return {p,a,posted,rows,gap,recovery,missingAssets,undatedExpected,unclassified,hasExpected:expected.length>0};
}
function rentalCashLabels(s){
  const moneyOrDash=v=>v==null?'—':sar(v/100);
  return [
    ['Cumulative Net Cash Flow',s.rows.length?moneyOrDash(s.rows.at(-1).plan)+' planned':'Not available'],
    ['Funding Gap',s.gap==null||s.missingAssets?'Incomplete cash dates':moneyOrDash(s.gap)],
    ['Expected Cost Recovery',!s.missingAssets&&!s.undatedExpected&&s.hasExpected&&s.recovery?s.recovery:'Not established']
  ];
}
function rentalReport(order,range={}){
  const snapshot=rentalCashSnapshot(order,range);
  if(!snapshot)return '';
  const {p,a,posted,rows,missingAssets,undatedExpected,unclassified}=snapshot;
  const sizes=(lane,label)=>costLines(order,lane).lines.filter(x=>x.r.rentalPhase===label).reduce((s,x)=>s+x.cents,0);
  const totalQty=Object.values(a.output||{}).reduce((s,v)=>s+Number(v),0), op=costLines(order,'actual').lines.filter(r=>r.r.rentalPhase==='Operations'&&r.key!=='assets'&&r.r.class!=='CAPEX / investment'), opMonths=new Set(op.map(x=>x.month));
  const opCost=op.reduce((s,r)=>s+r.cents,0), outputMonths=Object.keys(a.output||{}).sort();
  const covered=!!(totalQty>0&&op.length&&outputMonths.every(m=>opMonths.has(m))&&op.every(x=>Object.hasOwn(a.output||{},x.month)));
  const operatingInvoices=posted.filter(r=>r.kind===REG&&outputMonths.includes(r.rentalServiceMonth));
  const billedOp=operatingInvoices.reduce((s,r)=>s+grossC(r),0);
  const billedCoverage=outputMonths.every(m=>operatingInvoices.some(r=>r.rentalServiceMonth===m));
  const fmtMoney=v=>v==null?'—':sar(v/100), facts=[['Planned commissioning',p.plannedStart],['Actual commissioning',a.commissioned||'Not recorded'],['Planned setup cost',fmtMoney(sizes('plan','Setup'))],['Planned operating cost',fmtMoney(sizes('plan','Operations'))],['Actual setup cost',fmtMoney(sizes('actual','Setup'))],['Actual operating cost',fmtMoney(sizes('actual','Operations'))],...rentalCashLabels(snapshot),['Accepted production ('+(order.projectLifecycle?.unit||'m³')+')',outputMonths.length?fmt(totalQty):'Not recorded'],['Actual direct OPEX per accepted '+(order.projectLifecycle?.unit||'m³'),covered?fmtMoney(opCost/totalQty):'Not enough matched data'],['Billing less direct OPEX (matched months)',billedOp>0&&opCost&&covered&&billedCoverage?fmtMoney(billedOp-opCost):'Not enough data']];
  const max=Math.max(1,...rows.flatMap(r=>[r.plan,r.actual??0])),min=Math.min(0,...rows.flatMap(r=>[r.plan,r.actual??0]));
  const w=Math.max(280,rows.length*62+44), xx=i=>22+i*62,yy=v=>14+(max-v)/(max-min)*125;
  const line=(k,color)=>{const ps=rows.flatMap((r,i)=>r[k]==null?[]:[xx(i)+','+yy(r[k])]);return ps.length?'<polyline points="'+ps.join(' ')+'" fill="none" stroke="'+color+'" stroke-width="3"/>'+ps.map(pt=>{const [x,y]=pt.split(',');return '<circle cx="'+x+'" cy="'+y+'" r="3" fill="'+color+'"/>';}).join(''):'';};
  return '<section class="panel rental-report"><h3>Rental lifecycle · '+esc(requestTitle(order))+'</h3><div class="grid kpis">'+facts.map(([k,v])=>'<div><span>'+esc(k)+'</span><strong>'+esc(v)+'</strong></div>').join('')+
    '</div><p class="muted">Excludes VAT, terminal sale proceeds and overhead allocations. Forecast uses supplier due dates where entered, otherwise estimated cost dates. Actual cash uses only recorded payments and receipts. Scope: one client purchase order; funding uses monthly closing balances.</p>'+
    (unclassified?' <p>Planned cost without a stage: '+fmtMoney(unclassified)+'. Tag the cost lines to include them in stage totals.</p>':'')+(missingAssets?' <p>Capital acquisition dates missing: '+missingAssets+'.</p>':'')+(undatedExpected?' <p>Undated expected collections: '+fmtMoney(undatedExpected)+'.</p>':'')+
    (rows.length?'<h4>Cumulative Net Cash Flow</h4><p class="legend"><span>Planned</span> <span>Actual recorded</span></p><div class="table"><svg width="'+w+'" height="166" role="img" aria-label="Cumulative net cash flow"><line x1="0" x2="'+w+'" y1="'+yy(0)+'" y2="'+yy(0)+'" stroke="#849caf"/>'+line('plan','#1f5898')+line('actual','#00796d')+rows.map((r,i)=>'<text x="'+xx(i)+'" y="158" font-size="10" fill="#37536d">'+r.m+'</text>').join('')+'</svg></div>'+
      '<details><summary>Monthly cash flow values</summary>'+table(['Month','Planned cash out','Actual paid','Expected collection','Actual receipt','Planned cumulative net','Recorded cumulative net'],rows.map(r=>[r.m,fmtMoney(r.plannedCosts),r.actual==null?'—':fmtMoney(r.actualPayments),fmtMoney(r.expected),r.actual==null?'—':fmtMoney(r.receipts),fmtMoney(r.plan),fmtMoney(r.actual)]))+'</details>':'<p>No dated cash flow in this period.</p>')+'</section>';
}
