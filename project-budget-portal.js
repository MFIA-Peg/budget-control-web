(()=>{'use strict';
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const opt=(v,t,s)=>'<option value="'+esc(v)+'"'+(String(v)===String(s)?' selected':'')+'>'+esc(t)+'</option>';
const uid=c=>String(c.company_id??c.id??'');
const name=c=>c.company_name||c.name||c.label||uid(c);
const yearNow=()=>new Date().getFullYear();
const cash=x=>x==null?'Not available':new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR'}).format(x);
const finite=x=>x!=null&&x!==''&&Number.isFinite(Number(x));
let prefs={year:yearNow(),company:'',department:'',project:''},importCompany='';
const unique=cs=>[...new Map((cs||[]).filter(uid).map(c=>[uid(c),c])).values()];
const complete=(r,y)=>new Set((r.coverage||[]).filter(x=>x.closed===true&&String(x.month).startsWith(String(y)+'-')).map(x=>String(x.month).slice(0,7))).size===12;
const sum=(rs,k,p=()=>true)=>rs.length&&rs.every(r=>r&&p(r)&&finite(r.totals?.[k]))?rs.reduce((a,r)=>a+Number(r.totals[k]),0):null;
function monthlyChart(source,year,{title,annualKey,securedKey,actualKey,actualLabel,note}){
 const keys=Array.from({length:12},(_,i)=>String(year)+'-'+String(i+1).padStart(2,'0'));
 const monthNames=['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
 const rows=keys.map((month,i)=>{
  const rs=source.map(x=>({x,m:(x.r?.monthly||[]).find(z=>String(z.month).slice(0,7)===month)}));
  const strict=k=>rs.length&&rs.every(({m})=>finite(m?.[k]))?rs.reduce((v,{m})=>v+Number(m[k]),0):null;
  const actuals=rs.filter(({x,m})=>x.periods.has(month)&&finite(m?.[actualKey]));
  return {name:monthNames[i],budgeted:strict(annualKey),secured:strict(securedKey),actual:actuals.length?actuals.reduce((v,{m})=>v+Number(m[actualKey]),0):null,count:actuals.length};
 });
 const values=rows.flatMap(r=>['budgeted','secured','actual'].map(k=>r[k]).filter(finite));
 const hasValues=values.length>0,lo=Math.min(0,...values),hi=Math.max(1,...values),y=v=>20+(hi-v)/(hi-lo)*150,zero=y(0);
 const series=[['budgeted','#315b86','Annual budget'],['secured','#09866c','Secured work'],['actual','#c77920',actualLabel]];
 const bars=rows.map((r,i)=>{const x=63+i*57;const columns=series.map(([k,color,label],j)=>{
   if(!finite(r[k]))return '';
   const v=r[k],yy=y(v);return '<rect x="'+(x+j*14)+'" y="'+Math.min(zero,yy)+'" width="12" height="'+Math.max(0.9,Math.abs(zero-yy))+'" fill="'+color+'"'+(k==='actual'&&r.count<source.length?' opacity=".65"':'')+'><title>'+esc(r.name+' · '+label+' · '+cash(v)+(k==='actual'?' · '+r.count+' of '+source.length+' companies':''))+'</title></rect>';
  }).join('');
  return columns+'<text x="'+(x+20)+'" y="190" text-anchor="middle" font-size="11">'+r.name+'</text>';
 }).join('');
 const tick=v=>new Intl.NumberFormat('en',{notation:'compact',maximumFractionDigits:1}).format(v);
 const legend='<div class="enterprise-legend">'+series.map(([k,c,label])=>'<span><i style="background:'+c+'"></i>'+esc(label)+'</span>').join('')+'</div>';
 return '<section class="panel enterprise-chart"><h3>'+esc(title)+'</h3>'+legend+'<div class="table"><svg viewBox="0 0 760 200" role="img" aria-label="'+esc(title+' · monthly comparison')+'" style="width:100%;min-width:480px"><text x="8" y="12" font-size="10">SAR</text>'+(hasValues?'<text x="8" y="24" font-size="11">'+tick(hi)+'</text><text x="8" y="'+(zero+4)+'" font-size="10">0</text>'+(lo<0?'<text x="8" y="170" font-size="10">'+tick(lo)+'</text>':''):'')+'<line x1="56" x2="752" y1="'+zero+'" y2="'+zero+'" stroke="#8799ab"/>'+bars+(!hasValues?'<text x="400" y="95" text-anchor="middle" font-size="15">No approved or imported values yet</text>':'')+'</svg></div><p class="muted">'+esc(note)+' Missing amounts are not zero; only available bars are drawn.</p></section>';
}
function dashboardCharts(source,year){
 const metrics=[
  {title:'Revenue · monthly',annualKey:'annualRevenue',securedKey:'securedRevenue',actualKey:'actualRevenue',actualLabel:'Verified ERP revenue',note:'Actual revenue uses verified comparable periods, not invoice billing.'},
  {title:'Costs · monthly',annualKey:'annualCost',securedKey:'securedCost',actualKey:'actualCost',actualLabel:'ERP actual cost',note:'Actual cost includes imported periods; lighter bars indicate partial company coverage.'},
  {title:'Profit · monthly',annualKey:'annualProfit',securedKey:'securedProfit',actualKey:'actualProfit',actualLabel:'Comparable ERP profit',note:'Actual profit uses verified comparable periods only.'}
 ];
 return '<div class="enterprise-charts">'+metrics.map(metric=>monthlyChart(source,year,metric)).join('')+'</div>';
}
function monthlyComparison(source,year,projectSelected){
 const metrics=[['Revenue','annualRevenue','securedRevenue','actualRevenue'],['Costs','annualCost','securedCost','actualCost'],['Profit','annualProfit','securedProfit','actualProfit']];
 const monthNames=['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
 const months=monthNames.map((label,i)=>{
  const month=String(year)+'-'+String(i+1).padStart(2,'0');
  const rows=source.map(x=>({x,m:(x.r?.monthly||[]).find(z=>String(z.month).slice(0,7)===month)}));
  return {label,values:metrics.flatMap(([_,a,b,c])=>{
   const strict=k=>rows.length&&rows.every(({m})=>finite(m?.[k]))?rows.reduce((n,{m})=>n+Number(m[k]),0):null;
   const actual=rows.filter(({x,m})=>x.periods.has(month)&&finite(m?.[c]));
   return [{value:strict(a)},{value:strict(b)},{value:actual.length?actual.reduce((n,{m})=>n+Number(m[c]),0):null,partial:actual.length>0&&actual.length<rows.length}];
  })};
 });
 const lanes=['Annual budget','Secured work','ERP actual'];
 const numeric=x=>x.value==null?'—':new Intl.NumberFormat('en-SA',{maximumFractionDigits:2,minimumFractionDigits:2}).format(x.value)+(x.partial?' *':'');
 const headers=metrics.map(m=>'<th colspan="3" scope="colgroup">'+esc(m[0])+'</th>').join('');
 const sub=metrics.map(()=>lanes.map(l=>'<th scope="col">'+esc(l)+'</th>').join('')).join('');
 return '<section class="panel enterprise-monthly"><h3>Monthly comparison · '+year+'</h3><p class="muted">Amounts in SAR. '+(projectSelected?'The annual company/department goal is not assigned to individual projects. Compare secured work with ERP actuals. ':'')+'Revenue and profit use verified comparable periods; costs include posted classified imports. — means unavailable; * indicates partial company coverage.</p><div class="table"><table id="enterprise-monthly-comparison"><thead><tr><th rowspan="2" scope="col">Month</th>'+headers+'</tr><tr>'+sub+'</tr></thead><tbody>'+months.map(r=>'<tr><th scope="row">'+r.label+'</th>'+r.values.map(x=>'<td>'+esc(numeric(x))+'</td>').join('')+'</tr>').join('')+'</tbody></table></div></section>';
}
function dashboard(host,{rpc,companies}){
 const cs=unique(companies);if(!cs.some(x=>uid(x)===prefs.company)){prefs.company='';prefs.department='';prefs.project='';}
 host.innerHTML='<section class="panel budget-enterprise"><h2>Budget Dashboard</h2><p class="muted">Annual goals, approved secured work and posted ERP results are separate. They are never added together.</p><div class="grid"><label class="field">Financial year<input id="enterprise-year" type="number" min="2000" max="2100" value="'+prefs.year+'"></label><label class="field">Company<select id="enterprise-company">'+opt('','All authorized companies',prefs.company)+cs.map(c=>opt(uid(c),name(c),prefs.company)).join('')+'</select></label><label class="field">Department<select id="enterprise-department"></select></label><label class="field">Project<select id="enterprise-project"></select></label></div><p id="enterprise-status" role="status"></p><div id="enterprise-results"></div></section>';
 const q=id=>host.querySelector('#'+id),status=q('enterprise-status'),out=q('enterprise-results'),dept=q('enterprise-department'),project=q('enterprise-project');let epoch=0;
 async function load(){const token=++epoch,y=Number(q('enterprise-year').value);if(!Number.isInteger(y)||y<2000||y>2100){status.textContent='Choose a valid financial year.';out.replaceChildren();return;}
  prefs.year=y;const selected=cs.filter(c=>!prefs.company||uid(c)===prefs.company);out.replaceChildren();status.textContent='Loading approved budget and ERP coverage…';
  const active=()=>status.isConnected&&epoch===token;
  if(prefs.company){
   const w=await rpc('project_budget_annual_workspace',{p_company:prefs.company,p_year:y}).catch(()=>null);if(!active())return;
   const ds=w?.departments||[];if(!ds.some(d=>String(d.id)===prefs.department))prefs.department='';
   const allCompany=w?.canCompany!==false;
   if(!allCompany&&!prefs.department&&ds.length===1)prefs.department=String(ds[0].id);
   dept.innerHTML=opt('',allCompany?'All authorized departments':'Choose an authorized department',prefs.department)+ds.map(d=>opt(d.id,d.name,prefs.department)).join('');dept.disabled=!ds.length;
   const ps=[...new Map((w?.projects||[]).filter(p=>prefs.department?String(p.departmentId)===prefs.department:allCompany).map(p=>[String(p.id),p])).values()];
   if(!ps.some(p=>String(p.id)===prefs.project))prefs.project='';
   project.innerHTML=opt('','All authorized projects',prefs.project)+ps.map(p=>opt(p.id,p.name,prefs.project)).join('');project.disabled=!ps.length;
   if(!allCompany&&!prefs.department){status.textContent='Choose an authorized department to view its dashboard.';return;}
  }else{prefs.department='';prefs.project='';dept.innerHTML=opt('','Choose a company to filter departments','');dept.disabled=true;project.innerHTML=opt('','Choose a company to filter projects','');project.disabled=true;}
  const result=await Promise.all(selected.map(async c=>({c,r:await rpc(prefs.project?'project_budget_project_coverage_report':'project_budget_coverage_report',{p_company:uid(c),p_year:y,p_department:prefs.department?Number(prefs.department):null,...(prefs.project?{p_project:Number(prefs.project)}:{})}).catch(()=>null)})));if(!active())return;
  const rs=result.map(x=>x.r),ready=rs.filter(Boolean);status.textContent=!selected.length?'No authorized companies.':ready.length<selected.length?'Some company results are unavailable. Annual and secured group totals are withheld; actuals show only covered observations.':'';
  const actualCash=x=>x==null?'—':cash(x);
  const perCompany=result.map(({c,r})=>{
   const coverage=(r?.monthly||[]).filter(x=>x.actualThrough&&String(x.month).startsWith(String(y)+'-'));
   const periods=new Set(coverage.map(x=>String(x.month).slice(0,7)));
   const latest=coverage.map(x=>x.actualThrough).sort().at(-1)||null;
   const rows=coverage.filter(x=>finite(x.actualCost));
   const amount=rows.length===periods.size&&rows.length?rows.reduce((a,m)=>a+Number(m.actualCost),0):null;
   return {c,r,coverage,periods,latest,amount,hasNotes:!!(r?.warnings||[]).length};
  });
  const covered=perCompany.filter(x=>x.amount!==null),actual=covered.length?covered.reduce((a,x)=>a+x.amount,0):null;
  const cutoff=covered.map(x=>x.latest).filter(Boolean).sort().at(-1)||null;
  const annualRevenue=sum(rs,'annualRevenue'),annualCost=sum(rs,'annualCost'),securedRevenue=sum(rs,'securedRevenue'),securedCost=sum(rs,'securedCost');
  const postedMetric=key=>{
   const observations=perCompany.flatMap(c=>c.coverage.filter(m=>finite(m[key])).map(m=>({company:uid(c.c),through:m.actualThrough,value:Number(m[key])})));
   return {value:observations.length?observations.reduce((n,m)=>n+m.value,0):null,companies:new Set(observations.map(m=>m.company)).size,months:observations.length,through:observations.map(m=>m.through).sort().at(-1)||null};
  };
  const recognizedToDate=postedMetric('recognizedRevenueToDate'),recognized=postedMetric('actualRevenue'),recognizedProjects=postedMetric('actualProjectRecognizedRevenue'),profit=postedMetric('actualProfit'),directSales=postedMetric('actualSalesRevenue');
  const metricNote=(label,m)=>m.value===null?'':label+' includes '+m.companies+' of '+selected.length+' companies / '+m.months+' company-months through '+m.through+'. ';
  const billed=rs.filter(r=>finite(r?.totals?.actualProjectBilling)),billing=billed.length?billed.reduce((n,r)=>n+Number(r.totals.actualProjectBilling),0):null;
  const gap=annualRevenue!==null&&securedRevenue!==null?annualRevenue-securedRevenue:null;
  const pct=annualRevenue>0&&securedRevenue!==null?100*securedRevenue/annualRevenue:null;
  const notes=[...new Set(ready.flatMap(r=>(r.warnings||[]).map(x=>typeof x==='string'?x:x?.message||JSON.stringify(x))))];
  const cell=v=>'<td>'+actualCash(v)+'</td>';
  const row=(label,baseline,secured,posted)=>'<tr><th scope="row">'+label+'</th>'+cell(baseline)+cell(secured)+cell(posted)+'</tr>';
  const scopeLabel=prefs.company?(name(selected[0]||{})+(prefs.department?' · '+(dept.selectedOptions[0]?.textContent||'Department'):' · All authorized departments')):'All authorized companies';
  const fullScopeLabel=scopeLabel+(prefs.project?' · '+(project.selectedOptions[0]?.textContent||'Project'):'');
  out.innerHTML='<h3 class="enterprise-scope">'+esc(fullScopeLabel)+' · '+y+'</h3>'+(prefs.project?'<p class="enterprise-empty-note">Project view: annual company and department goals remain at their own level. Compare approved secured project work with posted ERP results.</p>':(annualRevenue===null&&annualCost===null)?'<p class="enterprise-empty-note">Approved annual totals are not yet available for this selection. To enter it: Estimated Budgets → New Budget → Company Annual Budget or Department Annual Budget.</p>':'')+'<div class="grid enterprise-tiles"><div class="kpi"><span>Annual revenue goal</span><strong>'+actualCash(annualRevenue)+'</strong></div><div class="kpi"><span>Secured revenue plan</span><strong>'+actualCash(securedRevenue)+'</strong></div><div class="kpi"><span>Secured coverage</span><strong>'+(pct===null?'—':pct.toFixed(1)+'%')+'</strong></div><div class="kpi"><span>Remaining revenue gap</span><strong>'+actualCash(gap)+'</strong></div><div class="kpi"><span>ERP actual cost · imported periods</span><strong>'+actualCash(actual)+'</strong></div></div>'
   +dashboardCharts(perCompany,y)+monthlyComparison(perCompany,y,!!prefs.project)
   +'<section class="panel"><h3>Financial coverage by lane</h3><div class="table"><table id="three-lane-summary"><thead><tr><th>Metric</th><th>Annual Budget</th><th>Secured Work</th><th>Actual · posted ERP</th></tr></thead><tbody>'
   +row('Revenue plan / ERP recognized revenue to date',annualRevenue,securedRevenue,recognizedToDate.value)+row('Verified recognized revenue · comparable periods',null,null,recognized.value)+row('Costs',annualCost,securedCost,actual)+row('Planned / comparable actual profit',sum(rs,'annualProfit'),sum(rs,'securedProfit'),profit.value)+row('Direct-sales ledger revenue',null,null,directSales.value)+row('Project recognized revenue · ERP ledger',null,null,recognizedProjects.value)+row('Project invoice billing · separate source'+(billing!==null?' ('+billed.length+' of '+selected.length+' companies)':''),null,null,billing)+'</tbody></table></div><p class="muted">Annual Budget is the original approved goal. Secured Work is approved awarded-project budgets only. ERP recognized revenue to date includes open periods and may be partial; verified revenue and comparable profit include only confirmed observations. Invoice billing is not recognized revenue. '+esc(metricNote('Recognized revenue to date',recognizedToDate)+metricNote('Verified recognized revenue',recognized)+metricNote('Comparable profit',profit))+'</p></section>'
   +'<p id="enterprise-coverage" class="muted">'+(covered.length?'Actual includes '+covered.length+' of '+selected.length+' selected companies with '+covered.reduce((a,x)=>a+x.periods.size,0)+' covered company-months. Latest included import: '+esc(cutoff)+'. Each company may have a different cutoff.':'No usable ERP actuals have been imported for this selection.')+'</p>'
   +'<div class="table"><table><thead><tr><th>Company</th><th>Annual revenue</th><th>Secured revenue</th><th>Actual cost · available periods</th><th>ERP source date</th><th>Covered months</th><th>Excluded budget references</th><th>Unresolved ERP rows</th></tr></thead><tbody>'+perCompany.map(({c,r,amount,latest,periods})=>'<tr><th scope="row">'+esc(name(c))+'</th>'+cell(r?.totals?.annualRevenue)+cell(r?.totals?.securedRevenue)+cell(amount)+'<td>'+esc(latest||'Not imported')+'</td><td>'+periods.size+' / 12</td><td>'+esc(r?.counts?.excluded??'—')+'</td><td>'+esc(r?.totals?.unclassifiedRows??'—')+'</td></tr>').join('')+'</tbody></table></div>'
   +(notes.length?'<h3>Coverage and classification notes</h3><ul>'+notes.map(t=>'<li>'+esc(t)+'</li>').join('')+'</ul>':'');

 }
 q('enterprise-year').onchange=load;q('enterprise-company').onchange=e=>{prefs.company=e.target.value;prefs.department='';prefs.project='';load();};dept.onchange=e=>{prefs.department=e.target.value;prefs.project='';load();};project.onchange=e=>{prefs.project=e.target.value;load();};load();
}
async function importAccess(rpc,companies){return (await Promise.all(unique(companies).map(async c=>{try{const p=await rpc('project_budget_erp_catalog',{p_company:uid(c)});return p&&(p.finance===true||p.controller===true||p.canImport===true||Object.hasOwn(p,'mapping_version'))?{...c,finance:p.finance===true}:null;}catch{return null;}}))).filter(Boolean);}
function actual(host,{rpc,companies}){
 const cs=unique(companies);if(!cs.some(c=>uid(c)===importCompany))importCompany=cs[0]?uid(cs[0]):'';
 host.innerHTML='<section class="panel"><h2>Actual Cost Import</h2>'+(!cs.length?'<p>No Finance or Controller import authority.</p>':'<label class="field">Company<select id="central-erp-company">'+cs.map(c=>opt(uid(c),name(c),importCompany)).join('')+'</select></label><div id="central-erp-host"></div>')+'</section>';
 if(!cs.length)return;const s=host.querySelector('select'),h=host.querySelector('#central-erp-host');const mount=()=>{
  const co=importCompany,child=document.createElement('div'),config=document.createElement('div');h.replaceChildren(child,config);
  const openERP=()=>window.ProjectBudgetERP.mount(child,{rpc,company:co});openERP();
  if(cs.find(c=>uid(c)===co)?.finance)salesConfig(config,rpc,co,openERP);
 };
 s.onchange=()=>{if(!confirm('Switch company? Unsaved selections will be cleared. Staged imports remain saved in the original company.')){s.value=importCompany;return;}importCompany=s.value;mount();};mount();
}
async function salesConfig(host,rpc,company,onChange){
 const load=async()=>{
  const [data,scope]=await Promise.all([rpc('project_budget_sales_config',{p_company:company}),rpc('project_budget_annual_workspace',{p_company:company,p_year:prefs.year})]);
  if(!host.isConnected)return;
  host.innerHTML='<details class="panel"><summary>Finance · Direct-sales mapping</summary><p>Match exact ERP source codes. Saving changes the mapping version; revalidate any staged import before activation.</p><div id="sales-config-status" role="status"></div><form id="sales-reference-form"><h3>Direct-sales reference</h3><div class="grid"><label class="field">Existing reference<select name="existing">'+opt('','Add reference','')+(data.references||[]).map(x=>opt(x.code,x.code+' · '+x.name,'')).join('')+'</select></label><label class="field">ERP dimension code<input name="code" required pattern="[0-9]+"></label><label class="field">Name<input name="name" required maxlength="500"></label><label class="field">Business reference<input name="reference" required maxlength="120"></label><label class="field">Department<select name="departmentId" required>'+opt('','Choose department','')+(scope.departments||[]).map(x=>opt(x.id,x.name,'')).join('')+'</select></label><label><input name="enabled" type="checkbox" checked> Enabled</label></div><button type="submit">Save sales reference</button></form><form id="sales-account-form"><h3>Direct-sales revenue or discount account</h3><div class="grid"><label class="field">Existing account<select name="existing">'+opt('','Add account','')+(data.accounts||[]).map(x=>opt(x.code,x.code+' · '+x.name,'')).join('')+'</select></label><label class="field">ERP account code<input name="code" required maxlength="120"></label><label class="field">Account name<input name="name" required maxlength="500"></label><label class="field">Kind<select name="kind">'+opt('revenue','Revenue','revenue')+opt('discount','Discount','')+'</select></label><label class="field">Source category<select name="category">'+['revenue','expenses','other expenses'].map(x=>opt(x,x,'revenue')).join('')+'</select></label><label class="field">Source expense flag<select name="expenseFlag">'+opt('unchecked','Unchecked','unchecked')+opt('checked','Checked','')+'</select></label><label><input name="enabled" type="checkbox" checked> Enabled</label></div><button type="submit">Save revenue account</button></form></details>';
  const bind=(id,rows,references)=>{
   const f=host.querySelector('#'+id),es=f.elements,btn=f.querySelector('[type=submit]'),status=host.querySelector('#sales-config-status');
   es.existing.onchange=()=>{const value=es.existing.value,record=rows.find(x=>String(x.code)===value);f.reset();es.existing.value=value;es.code.readOnly=!!record;if(record)for(const [k,v] of Object.entries(record))if(es[k]){if(k==='enabled')es[k].checked=v===true;else es[k].value=v??'';}};
   f.onsubmit=async e=>{e.preventDefault();if(!f.reportValidity())return;const item=Object.fromEntries(new FormData(f));delete item.existing;item.enabled=es.enabled.checked;if(!confirm('Save this mapping for the selected company? Existing imports must be revalidated.'))return;
    btn.disabled=true;try{await rpc('project_budget_sales_config_save',{p_company:company,p_references:references?[item]:[],p_revenue_accounts:references?[]:[item]});if(!host.isConnected)return;onChange();await load();host.querySelector('details').open=true;host.querySelector('#sales-config-status').textContent='Mapping saved.';}catch(err){status.textContent=err.message||'Could not save the mapping.';}finally{btn.disabled=false;}
   };
  };bind('sales-reference-form',data.references||[],true);bind('sales-account-form',data.accounts||[],false);
 };
 try{await load();}catch{if(host.isConnected)host.textContent='Direct-sales configuration is unavailable.';}
}
function coverageDetail(host,{rpc,companies}){
 const cs=unique(companies);host.innerHTML='<section class="panel"><h2>Budget coverage detail</h2><div class="grid"><label class="field">Company<select id="coverage-company">'+cs.map(c=>opt(uid(c),name(c),prefs.company)).join('')+'</select></label><label class="field">Financial year<input id="coverage-year" type="number" min="2000" max="2100" value="'+prefs.year+'"></label><label class="field">Department<select id="coverage-dept"></select></label></div><p id="coverage-detail-status" role="status"></p><div id="coverage-detail-values"></div></section>';
 const q=id=>host.querySelector('#'+id),status=q('coverage-detail-status'),out=q('coverage-detail-values'),dept=q('coverage-dept');let token=0;
 async function load(reset=false){
  const gen=++token,company=q('coverage-company').value,y=Number(q('coverage-year').value);if(!company||!Number.isInteger(y)||y<2000||y>2100){status.textContent='Choose a company and valid year.';return;}
  if(reset){const model=await rpc('project_budget_baseline_workspace',{p_company:company,p_year:y}).catch(()=>null);if(gen!==token||!out.isConnected)return;dept.innerHTML=opt('','All authorized departments','')+(model?.departments||[]).map(d=>opt(d.id,d.name,'')).join('');}
  status.textContent='Loading monthly budget coverage…';out.replaceChildren();
  try{const data=await rpc('project_budget_coverage_report',{p_company:company,p_year:y,p_department:dept.value?Number(dept.value):null});if(gen!==token||!out.isConnected)return;
   const display=v=>v==null?'—':cash(v),cols=['annualRevenue','annualCost','securedRevenue','securedCost','actualCost','actualSalesRevenue','actualProjectRecognizedRevenue','recognizedRevenueToDate','actualRevenue','actualProjectBilling','actualProfit','revenueGap'];
   out.innerHTML='<div class="table"><table><thead><tr><th>Month</th><th>Annual revenue</th><th>Annual cost</th><th>Secured revenue</th><th>Secured cost</th><th>ERP cost</th><th>Direct-sales ledger revenue</th><th>Project recognized revenue</th><th>Recognized revenue to date</th><th>Verified recognized revenue</th><th>Project billing · invoices</th><th>Comparable profit</th><th>Revenue gap</th><th>Coverage date</th></tr></thead><tbody>'+(data.monthly||[]).map(r=>'<tr><th>'+esc(r.month)+'</th>'+cols.map(k=>'<td>'+display(r[k])+'</td>').join('')+'<td>'+esc(r.actualThrough||'—')+'</td></tr>').join('')+'</tbody></table></div><p class="muted">The three lanes are separate. Recognized revenue to date includes open periods and may be partial. Verified recognized revenue and comparable profit appear only where the server confirms the observation. Project invoice billing remains a separate source.</p>';status.textContent='';
  }catch(e){if(gen===token&&out.isConnected)status.textContent=e.message;}
 }
 q('coverage-company').onchange=()=>load(true);q('coverage-year').onchange=()=>load(true);dept.onchange=()=>load(false);load(true);
}
function baseline(host,{rpc,companies,initial,canCreateProject=false}){
 const cs=unique(companies),state={company:String(initial?.company||uid(cs[0]||{})),year:initial?.year||prefs.year,kind:initial?.kind||'company',department:String(initial?.department??'')};let epoch=0;
 host.innerHTML='<section class="panel"><h2>Annual Budget · original baseline</h2><p>No secured project values are included in this baseline.</p><div class="grid"><label class="field">Company<select id="baseline-company">'+cs.map(c=>opt(uid(c),name(c),state.company)).join('')+'</select></label><label class="field">Financial year<input id="baseline-year" type="number" min="2000" max="2100" value="'+esc(state.year)+'"></label></div><p id="baseline-status" role="status"></p><div id="baseline-editor"></div></section>';
 const $=id=>host.querySelector('#'+id),status=$('baseline-status'),editor=$('baseline-editor');
 async function load(){
  const mark=++epoch;editor.replaceChildren();status.textContent='Loading baseline…';
  try{
   const w=await rpc('project_budget_baseline_workspace',{p_company:state.company,p_year:state.year});if(!editor.isConnected||mark!==epoch)return;status.textContent='';
   const departments=(w.departments||[]),rows=(w.rows||[]).filter(r=>initial?.planId?String(r.id)===String(initial.planId):true);
   const canEdit=r=>r.departmentId==null?!!(w.canFinance||w.canEditCompany):!!(w.canFinance||departments.find(d=>String(d.id)===String(r.departmentId))?.canEdit);
   const editing=!!(w.canEditCompany||w.canFinance||departments.some(d=>d.canEdit));
   const actions=r=>{const names=r.actions||r.allowedActions||(!canEdit(r)?[]:r.status==='draft'||r.status==='returned'?['submit']:r.status==='submitted'&&w.canFinance?['approve','return']:[]);return names.map(a=>'<button type="button" data-baseline-row="'+esc(r.id)+'" data-baseline-action="'+esc(a)+'">'+esc(a)+'</button>').join(' ');};
   const form=editing?'<form id="baseline-form"><div class="grid"><label class="field">Scope<select name="departmentId">'+(w.canFinance||w.canEditCompany?opt('','Company-wide baseline',state.department):'')+departments.filter(d=>w.canFinance||d.canEdit).map(d=>opt(d.id,d.name,state.department)).join('')+'</select></label><label class="field">Budget type<select name="kind">'+opt('revenue','Revenue goal','revenue')+opt('cost','Cost budget','')+'</select></label><label class="field">Cost category<select name="category">'+opt('revenue','Revenue','revenue')+'</select></label></div><div class="grid">'+Array.from({length:12},(_,i)=>'<label class="field">'+esc(new Date(2020,i,1).toLocaleString('en',{month:'long'}))+'<input type="number" name="month-'+(i+1)+'" min="0" step=".01"></label>').join('')+'</div><button type="submit">Save baseline draft</button></form>':'';
   editor.innerHTML=form+'<h3>Authorized baseline records</h3><div class="table"><table><thead><tr><th>Scope</th><th>Month</th><th>Type</th><th>Category</th><th>Amount</th><th>Status</th><th></th></tr></thead><tbody>'+rows.map(r=>'<tr><td>'+esc(r.departmentId==null?'Company-wide':departments.find(d=>String(d.id)===String(r.departmentId))?.name||'Department')+'</td><td>'+esc(r.month)+'</td><td>'+esc(r.kind)+'</td><td>'+esc(r.category)+'</td><td>'+cash(r.amount)+'</td><td>'+esc(r.status)+'</td><td>'+actions(r)+'</td></tr>').join('')+'</tbody></table></div>';
   const f=$('baseline-form');if(f){const es=f.elements;const cat=()=>{es.category.innerHTML=es.kind.value==='revenue'?opt('revenue','Revenue','revenue'):(w.categories||[]).filter(c=>c.enabled!==false&&c.key!=='revenue').map(c=>opt(c.key,c.label,'')).join('');};es.kind.onchange=cat;
    if(state.kind==='department'&&!state.department){const d=departments.find(d=>d.canEdit||w.canFinance);if(d)es.departmentId.value=String(d.id);}
    cat();f.onsubmit=async e=>{e.preventDefault();const dept=es.departmentId.value||null,kind=es.kind.value,category=es.category.value;
      if(!category){status.textContent='Choose a category.';return;}
      const payload=[];
      for(let i=1;i<=12;i++){const v=es['month-'+i].value;if(v==='')continue;const month=state.year+'-'+String(i).padStart(2,'0')+'-01';const prior=(w.rows||[]).find(r=>String(r.departmentId??'')===String(dept??'')&&String(r.month).slice(0,10)===month&&r.kind===kind&&r.category===category);
       if(prior&&!['draft','returned'].includes(prior.status)){status.textContent='An approved or pending baseline already exists for '+month+'. Return it through the approval workflow before editing.';return;}
       payload.push({...(prior?{id:prior.id,version:prior.version}:{}),departmentId:dept,kind,category,month,amount:v});}
      if(!payload.length){status.textContent='Enter at least one monthly amount.';return;}
      const btn=f.querySelector('button');btn.disabled=true;
      try{await rpc('project_budget_baseline_save',{p_company:state.company,p_year:state.year,p_rows:payload,p_force_draft:true});await load();status.textContent='Baseline draft saved.';}catch(err){status.textContent=err.message;btn.disabled=false;}
    };}
   if(editing&&window.ProjectBudgetCombined){const combined=document.createElement('section');combined.id='baseline-combined-import';editor.append(combined);window.ProjectBudgetCombined.mount(combined,{rpc,company:state.company,year:state.year,workspace:w,canCreateProject,onSaved:async()=>{await load();status.textContent='Department workbook drafts saved. Return to Estimated Budgets to review each individually.';}});}
   editor.querySelectorAll('[data-baseline-action]').forEach(b=>b.onclick=async()=>{const r=rows.find(x=>String(x.id)===b.dataset.baselineRow),action=b.dataset.baselineAction;if(!r)return;const reason=action==='return'?prompt('Enter return reason'):'';if(reason===null)return;b.disabled=true;try{await rpc('project_budget_baseline_action',{p_company:state.company,p_id:r.id,p_version:r.version,p_action:action,p_reason:reason});await load();status.textContent='Baseline action complete.';}catch(err){status.textContent=err.message;b.disabled=false;}});
  }catch(err){if(mark===epoch&&editor.isConnected)status.textContent=err.message||'Baseline not available.';}
 }
 $('baseline-company').onchange=e=>{state.company=e.target.value;state.department='';load();};$('baseline-year').onchange=e=>{const y=Number(e.target.value);if(Number.isInteger(y)&&y>=2000&&y<=2100){state.year=y;load();}else status.textContent='Choose a valid year.';};if(cs.length)load();else status.textContent='No authorized companies.';
}
function register(host,{rpc,companies,openPlan}){
 const cs=unique(companies);host.innerHTML='<h3>Company, department and sales plans</h3><div class="grid"><label class="field">Financial year<input id="combined-register-year" type="number" min="2000" max="2100" value="'+prefs.year+'"></label><label class="field">Company<select id="combined-register-company">'+opt('','All authorized companies',prefs.company)+cs.map(c=>opt(uid(c),name(c),prefs.company)).join('')+'</select></label></div><div id="combined-register-plans" role="status"></div>';
 const y=host.querySelector('input'),sel=host.querySelector('select'),out=host.querySelector('#combined-register-plans');let tick=0;
 async function load(){const t=++tick,year=Number(y.value);if(!Number.isInteger(year)||year<2000||year>2100){out.textContent='Choose a valid year.';return;}
  out.textContent='Loading authorized annual plans…';const data=await Promise.all(cs.filter(c=>!sel.value||sel.value===uid(c)).map(async c=>({c,w:await rpc('project_budget_annual_workspace',{p_company:uid(c),p_year:year}).catch(()=>null),baseline:await rpc('project_budget_baseline_workspace',{p_company:uid(c),p_year:year}).catch(()=>null)})));if(!out.isConnected||tick!==t)return;
  const rows=data.flatMap(({c,w,baseline})=>[...(w?.plans||[]),...(w?.directSalesPlans||w?.salesPlans||[])].map(r=>({c,w,r})).concat((baseline?.rows||[]).map(r=>({c,w:baseline,r:{...r,kind:'baseline_'+r.kind}}))));
  const listed=[...new Map(rows.map(x=>[[uid(x.c),x.r.kind,x.r.id??x.r.reference??x.r.departmentId].join(':'),x])).values()];
  out.innerHTML=(data.some(x=>!x.w)?'<p>Some annual plans could not be loaded.</p>':'')+(listed.length?'<div class="table"><table><thead><tr><th>Company</th><th>Plan</th><th>Department or reference</th><th>Status</th><th></th></tr></thead><tbody>'+listed.map(({c,w,r},i)=>'<tr><td>'+esc(name(c))+'</td><td>'+esc(({company_overhead:'Company G&A',department_overhead:'Department G&A',sales_revenue:'Direct Sales Revenue',sales_cost:'Direct Sales Cost',baseline_revenue:'Annual baseline · Revenue',baseline_cost:'Annual baseline · Cost'})[r.kind]||r.kind||'Direct Sales')+'</td><td>'+esc(r.reference||r.salesReference||w.departments?.find(d=>String(d.id)===String(r.departmentId))?.name||'Company-wide')+'</td><td>'+esc(r.status||'—')+'</td><td><button type="button" data-plan-open="'+i+'">Open</button></td></tr>').join('')+'</tbody></table></div>':'<p>No annual plans found in this scope.</p>');
  out.querySelectorAll('[data-plan-open]').forEach(b=>b.onclick=()=>{const {c,r}=listed[Number(b.dataset.planOpen)];openPlan({company:uid(c),year,department:r.departmentId,tab:r.kind?.startsWith('baseline_')?'baseline':r.kind?.includes('sales')||r.salesReference?'sales':'overheads',planId:r.id});});
 }y.onchange=sel.onchange=load;load();
}
window.BudgetPortalNext={dashboard,actual,register,importAccess,baseline,coverageDetail};
})();
