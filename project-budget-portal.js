(()=>{'use strict';
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const opt=(v,t,s)=>'<option value="'+esc(v)+'"'+(String(v)===String(s)?' selected':'')+'>'+esc(t)+'</option>';
const uid=c=>String(c.company_id??c.id??'');
const name=c=>c.company_name||c.name||c.label||uid(c);
const yearNow=()=>new Date().getFullYear();
const cash=x=>x==null?'Not available':new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR'}).format(x);
const finite=x=>x!=null&&x!==''&&Number.isFinite(Number(x));
const chartSeries=[['target','#315b86','Target'],['budget','#09866c','Budget'],['actual','#c77920','Actual']];
const chartLegend=series=>'<div class="enterprise-legend">'+series.map(([k,c,label])=>'<span><i style="background:'+c+'"></i>'+esc(label)+'</span>').join('')+'</div>';
const chartTick=v=>new Intl.NumberFormat('en',{notation:'compact',maximumFractionDigits:1}).format(v);
let prefs={year:yearNow(),company:'',department:'',project:'',companyChosen:false},importCompany='',readController=null;
function cancel(){readController?.abort();readController=null;}
function beginRead(){cancel();readController=new AbortController();return readController;}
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
 const hasValues=values.length>0,lo=Math.min(0,...values),hi=Math.max(lo===0?1:0,...values),y=v=>28+(hi-v)/(hi-lo)*190,zero=y(0);
 const series=[['budgeted',chartSeries[0][1],'Target'],['secured',chartSeries[1][1],'Budget'],['actual',chartSeries[2][1],actualLabel]];
 const ticks=hasValues?Array.from({length:5},(_,i)=>hi-(hi-lo)*i/4):[];
 const grid=ticks.map(v=>'<line x1="64" x2="752" y1="'+y(v)+'" y2="'+y(v)+'" stroke="#dce6ef"/><text x="58" y="'+(y(v)+4)+'" text-anchor="end" font-size="11">'+chartTick(v)+'</text>').join('');
 const bars=rows.map((r,i)=>{const x=69+i*57;const columns=series.map(([k,color,label],j)=>{
   if(!finite(r[k]))return '';
   const v=r[k],yy=y(v);return '<rect x="'+(x+j*14)+'" y="'+(v===0?zero-1:Math.min(zero,yy))+'" width="12" height="'+Math.max(1,Math.abs(zero-yy))+'" fill="'+color+'"'+(k==='actual'&&r.count<source.length?' opacity=".65"':'')+'><title>'+esc(r.name+' · '+label+' · '+cash(v)+(k==='actual'?' · '+r.count+' of '+source.length+' companies':''))+'</title></rect>';
  }).join('');
  return columns+'<text x="'+(x+20)+'" y="240" text-anchor="middle" font-size="12">'+r.name+'</text>';
 }).join('');
 return '<section class="panel enterprise-chart"><h3>'+esc(title)+'</h3>'+chartLegend(series)+'<div class="enterprise-plot" tabindex="0" aria-label="'+esc(title+' chart')+'"><svg viewBox="0 0 760 252" role="img" aria-label="'+esc(title+' · monthly comparison')+'"><text x="8" y="14" font-size="12">SAR</text>'+grid+'<line x1="64" x2="752" y1="'+zero+'" y2="'+zero+'" stroke="#8799ab"/>'+bars+(!hasValues?'<text x="410" y="117" text-anchor="middle" font-size="17">No approved or imported values yet</text>':'')+'</svg></div><p class="muted">'+esc(note)+' Missing amounts are not zero; only available bars are drawn.</p></section>';

}
function dashboardCharts(source,year){
 const metrics=[
  {title:'Revenue · monthly',annualKey:'annualRevenue',securedKey:'securedRevenue',actualKey:'actualRevenue',actualLabel:'Verified actual revenue',note:'Actual revenue uses verified comparable periods, not invoice billing.'},
  {title:'Costs · monthly',annualKey:'annualCost',securedKey:'securedCost',actualKey:'actualCost',actualLabel:'Actual cost',note:'Actual cost includes imported periods; lighter bars indicate partial company coverage.'},
  {title:'Profit · monthly',annualKey:'annualProfit',securedKey:'securedProfit',actualKey:'actualProfit',actualLabel:'Comparable actual profit',note:'Actual profit uses verified comparable periods only.'}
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
 const lanes=['Target','Budget','Actual'];
 const numeric=x=>x.value==null?'—':new Intl.NumberFormat('en-SA',{maximumFractionDigits:2,minimumFractionDigits:2}).format(x.value)+(x.partial?' *':'');
 const headers=metrics.map(m=>'<th colspan="3" scope="colgroup">'+esc(m[0])+'</th>').join('');
 const sub=metrics.map(()=>lanes.map(l=>'<th scope="col">'+esc(l)+'</th>').join('')).join('');
 return '<section class="panel enterprise-monthly"><h3>Monthly comparison · '+year+'</h3><p class="muted">Amounts in SAR. '+(projectSelected?'The annual company/department goal is not assigned to individual projects. Compare secured work with actuals. ':'')+'Revenue and profit use verified comparable periods; costs include posted classified imports. — means unavailable; * indicates partial company coverage.</p><div class="table"><table id="enterprise-monthly-comparison"><thead><tr><th rowspan="2" scope="col">Month</th>'+headers+'</tr><tr>'+sub+'</tr></thead><tbody>'+months.map(r=>'<tr><th scope="row">'+r.label+'</th>'+r.values.map(x=>'<td>'+esc(numeric(x))+'</td>').join('')+'</tr>').join('')+'</tbody></table></div></section>';
}
function costItemsChart(rows){
 const values=rows.flatMap(r=>chartSeries.map(([k])=>r[k]).filter(finite));
 const hasValues=values.length>0,lo=Math.min(0,...values),hi=Math.max(lo===0?1:0,...values);
 const left=235,right=735,x=v=>left+(v-lo)/(hi-lo)*(right-left),zero=x(0),height=45+rows.length*62;
 const ticks=hasValues?Array.from({length:5},(_,i)=>lo+(hi-lo)*i/4):[];
 const grid=ticks.map(v=>'<line x1="'+x(v)+'" x2="'+x(v)+'" y1="26" y2="'+(height-8)+'" stroke="#dce6ef"/><text x="'+x(v)+'" y="17" text-anchor="middle" font-size="11">'+chartTick(v)+'</text>').join('');
 const groups=rows.map((r,i)=>{
  const y=30+i*62;
  const words=String(r.label).split(/\s+/),lines=[''];
  for(const word of words){const last=lines.length-1;if((lines[last]+' '+word).trim().length>29&&lines[last])lines.push(word);else lines[last]=(lines[last]+' '+word).trim();}
  const label='<text x="8" y="'+(y+25-(lines.length-1)*7)+'" font-size="12"><title>'+esc(r.label)+'</title>'+lines.map((line,j)=>'<tspan x="8" dy="'+(j?14:0)+'">'+esc(line)+'</tspan>').join('')+'</text>';
  const bars=chartSeries.map(([k,c,label],j)=>{
   if(!finite(r[k]))return '';
   const v=r[k];return '<rect x="'+(v===0?zero-1:Math.min(zero,x(v)))+'" y="'+(y+j*15)+'" width="'+Math.max(1,Math.abs(x(v)-zero))+'" height="12" rx="2" fill="'+c+'"><title>'+esc(r.label+' · '+label+' · '+cash(v))+'</title></rect>';
  }).join('');
  return label+bars+(!chartSeries.some(([k])=>finite(r[k]))?'<text x="'+(left+8)+'" y="'+(y+26)+'" font-size="11" fill="#64748b">No data</text>':'')+'<line x1="4" x2="748" y1="'+(y+53)+'" y2="'+(y+53)+'" stroke="#edf2f7"/>';
 }).join('');
 return '<section class="panel enterprise-item-chart"><h3>Cost Items · Target vs Budget vs Actual</h3>'+chartLegend(chartSeries)+'<p class="muted">Amounts in SAR. Hover over a bar for its exact amount. Missing amounts are not zero.</p>'+(hasValues?'<div class="enterprise-plot" tabindex="0" aria-label="Cost items chart"><svg viewBox="0 0 760 '+height+'" role="img" aria-label="Cost items grouped comparison">'+grid+'<line x1="'+zero+'" x2="'+zero+'" y1="26" y2="'+(height-8)+'" stroke="#8799ab"/>'+groups+'</svg></div>':'<div class="enterprise-chart-empty">No approved or imported cost item values yet.</div>')+'</section>';
}
function costItemsTable(source,projectSelected){
 const labels={materials:'Materials Used',labor:'Direct Labor',equipment:'Rented Machinery & Equipment',services:'Logistics & Other Services',contract:'Subcontractors',assets:'Project Assets',supplies:'Tools, Safety & Consumables',administrative:'Administrative & General Costs',finance:'Financing Costs',zakat:'Zakat',other_expense:'Other Expenses'};
 const names=new Map(Object.entries(labels).slice(0,8));
 for(const {c,r} of source){for(const item of (c.categories||[])){const key=item.category_key??item.key;if(key&&key!=='revenue'&&(item.enabled!==false||r?.costItems?.some(x=>x.key===key)))names.set(key,item.label||labels[key]||key);}
  for(const item of (r?.costItems||[])){if(item.key&&!names.has(item.key))names.set(item.key,labels[item.key]||item.key);}
 }
 const read=(key,lane)=>{
  const vs=source.map(({r})=>r?.costItems?.find(x=>x.key===key)?.[lane]).filter(finite);
  return vs.length?vs.reduce((a,v)=>a+Number(v),0):null;
 };
 const B=window.ProjectBudgetBenchmarks,rank=k=>{const i=B?.order(k)??-1;return i<0?999:i;};const rows=[...names].sort((a,b)=>rank(a[0])-rank(b[0])).map(([key,label])=>({label:B?.map.has(key)?B.label(key):label,target:read(key,'target'),budget:read(key,'budget'),actual:read(key,'actual')}));
 const sumLane=lane=>{const vals=rows.map(r=>r[lane]).filter(finite);return vals.length?vals.reduce((a,v)=>a+Number(v),0):null;};
 const totalBudget=sumLane('budget')??(source.length&&source.every(x=>finite(x.r?.totals?.securedCost)&&Number(x.r.totals.securedCost)===0)?0:null);
 const val=v=>v===null?'—':cash(v);
 const row=r=>'<tr><th scope="row">'+esc(r.label)+'</th><td>'+val(r.target)+'</td><td>'+val(r.budget)+'</td><td>'+val(r.actual)+'</td></tr>';
 return costItemsChart(rows)+'<section class="panel enterprise-cost-items"><h3>Cost Item Comparison</h3><p class="muted">Target = approved annual department goals. Budget = approved awarded-project costs. Actual = posted classified costs. '+(projectSelected?'Annual department targets are not allocated to individual projects. ':'')+'Amounts shown are available amounts; blanks are not zero.</p><div class="table"><table id="enterprise-cost-item-comparison"><thead><tr><th>Cost item</th><th>Target</th><th>Budget</th><th>Actual</th></tr></thead><tbody>'+rows.map(row).join('')+'</tbody><tfoot>'+row({label:'Total available costs',target:sumLane('target'),budget:totalBudget,actual:sumLane('actual')})+'</tfoot></table></div></section>';
}
function dashboard(host,{rpc,companies,scopeHost,onScopeChange=()=>{}}){
 const cs=unique(companies);if(prefs.company&&!cs.some(x=>uid(x)===prefs.company)){prefs.company='';prefs.department='';prefs.project='';prefs.companyChosen=false;}if(!prefs.companyChosen&&cs.length===1)prefs.company=uid(cs[0]);
 const scopeMarkup='<h2>Budget Dashboard</h2><div class="grid enterprise-primary-scope"><label class="field">Financial year<input id="enterprise-year" type="number" min="2000" max="2100" value="'+prefs.year+'"></label><label class="field">Company<select id="enterprise-company">'+opt('','All authorized companies',prefs.company)+cs.map(c=>opt(uid(c),name(c),prefs.company)).join('')+'</select></label></div>';
 if(scopeHost){scopeHost.hidden=false;scopeHost.innerHTML=scopeMarkup;}
 host.innerHTML='<section class="panel budget-enterprise">'+(scopeHost?'':scopeMarkup)+'<div class="grid enterprise-secondary-scope"'+(prefs.company?'':' hidden')+'><label class="field">Department<select id="enterprise-department"></select></label><label class="field">Project<select id="enterprise-project"></select></label></div><p class="muted">Annual goals, approved secured work and posted actual results are separate. They are never added together.</p><p id="enterprise-status" role="status"></p><div id="enterprise-results"></div></section>';
 const q=id=>host.querySelector('#'+id)||scopeHost?.querySelector('#'+id),status=q('enterprise-status'),out=q('enterprise-results'),dept=q('enterprise-department'),project=q('enterprise-project');let epoch=0;const projectCache=new Map();
 const syncScope=()=>{host.querySelector('.enterprise-secondary-scope').hidden=!prefs.company;onScopeChange({...prefs});};
 syncScope();
 async function load(){const controller=beginRead(),token=++epoch,y=Number(q('enterprise-year').value);if(!Number.isInteger(y)||y<2000||y>2100){status.textContent='Choose a valid financial year.';out.replaceChildren();return;}
  prefs.year=y;syncScope();const selected=cs.filter(c=>!prefs.company||uid(c)===prefs.company);out.replaceChildren();status.textContent='Loading approved budget and actual coverage…';
  const active=()=>status.isConnected&&epoch===token&&!controller.signal.aborted;
  if(prefs.company){
   const company=selected[0],co=prefs.company;
   let w=company;
   if(!Array.isArray(company?.departments)){
    dept.innerHTML=opt('','Loading authorized departments…','');dept.disabled=true;
    w=await rpc('project_budget_baseline_workspace',{p_company:co,p_year:y},controller.signal).catch(()=>null);if(!active())return;
   }
   const ds=w?.departments||[];if(!ds.some(d=>String(d.id)===prefs.department))prefs.department='';
   const allCompany=w?.canCompany!==false;
   if(!allCompany&&!prefs.department&&ds.length===1)prefs.department=String(ds[0].id);
   dept.innerHTML=opt('',allCompany?'All authorized departments':'Choose an authorized department',prefs.department)+ds.map(d=>opt(d.id,d.name,prefs.department)).join('');dept.disabled=!ds.length;
   const pd=prefs.department,key=co+'|'+pd;
   const renderProjects=ps=>{
    if(!active())return;
    if(!ps.some(p=>String(p.id)===prefs.project))prefs.project='';
    project.innerHTML=opt('','All authorized projects',prefs.project)+ps.map(p=>opt(p.id,p.name,prefs.project)).join('');project.disabled=!ps.length;
   };
   if(!allCompany&&!pd){project.innerHTML=opt('','Choose an authorized department','');project.disabled=true;status.textContent='Choose an authorized department to view its dashboard.';return;}
   if(company.businessModel==='direct_sales'){prefs.project='';project.innerHTML=opt('','Direct Sales · no project budgets','');project.disabled=true;}
   else if(projectCache.has(key))renderProjects(projectCache.get(key));
   else{
    project.innerHTML=opt('','Loading authorized projects…','');project.disabled=true;
    rpc('project_budget_annual_project_choices',{p_company:co,p_department:pd?Number(pd):null},controller.signal).then(ps=>{
      if(!Array.isArray(ps))throw Error('Invalid project directory');
      projectCache.set(key,ps);renderProjects(ps);
    }).catch(()=>{if(active()){project.innerHTML=opt('','Project list unavailable · reselect company','');project.disabled=true;}});
   }
  }else{prefs.department='';prefs.project='';dept.innerHTML=opt('','Choose a company to filter departments','');dept.disabled=true;project.innerHTML=opt('','Choose a company to filter projects','');project.disabled=true;}
   const result=[];const queryDept=prefs.department,queryProject=prefs.project;
   // Group dashboard: one bounded API request for all current companies, not six serial requests.
   // The RPC calls the same individually authorized coverage report for each company.
   if(selected.length>1&&!queryDept&&!queryProject){
    for(let i=0;i<selected.length;i+=25){
     if(!active())return;const chunk=selected.slice(i,i+25);let reports;
     try{reports=await rpc('project_budget_group_coverage_report',{p_companies:chunk.map(uid),p_year:y},controller.signal);}catch(e){
      if(!active())return;
      // Older database compatibility only; do not amplify timeouts into a request storm.
      if(e.status===404){for(const c of chunk){if(!active())return;const r=await rpc('project_budget_coverage_report',{p_company:uid(c),p_year:y,p_department:null},controller.signal).catch(()=>null);result.push({c,r});}continue;}
     }
     if(!active())return;const byCompany=new Map(Array.isArray(reports)?reports.map(x=>[String(x.company_id),x.report]):[]);for(const c of chunk)result.push({c,r:byCompany.get(uid(c))||null});
    }
   }else for(const c of selected){if(!active())return;const r=await rpc(queryProject?'project_budget_project_coverage_report':'project_budget_coverage_report',{p_company:uid(c),p_year:y,p_department:queryDept?Number(queryDept):null,...(queryProject?{p_project:Number(queryProject)}:{})},controller.signal).catch(()=>null);result.push({c,r});}
   if(!active())return;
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
  const partialCompanyGoal=!prefs.project&&!prefs.department&&ready.some(r=>finite(r.totals?.expectedDepartmentMonths)&&
   (Number(r.totals?.revenueDepartmentMonths??0)<Number(r.totals.expectedDepartmentMonths)||Number(r.totals?.costDepartmentMonths??0)<Number(r.totals.expectedDepartmentMonths)));
  const gap=!partialCompanyGoal&&annualRevenue!==null&&securedRevenue!==null?annualRevenue-securedRevenue:null;
  const pct=!partialCompanyGoal&&annualRevenue>0&&securedRevenue!==null?100*securedRevenue/annualRevenue:null;
  const notes=[...new Set(ready.flatMap(r=>(r.warnings||[]).map(x=>String(typeof x==='string'?x:x?.message||JSON.stringify(x)).replace(/\bERP\b\s*/gi,''))))];
  const cell=v=>'<td>'+actualCash(v)+'</td>';
  const row=(label,baseline,secured,posted)=>'<tr><th scope="row">'+label+'</th>'+cell(baseline)+cell(secured)+cell(posted)+'</tr>';
  const scopeLabel=prefs.company?(name(selected[0]||{})+(prefs.department?' · '+(dept.selectedOptions[0]?.textContent||'Department'):' · All authorized departments')):'All authorized companies';
  const fullScopeLabel=scopeLabel+(prefs.company&&selected[0]?.businessModel?(' · '+({direct_sales:'Direct Sales',mixed:'Mixed',project_based:'Project-Based'}[selected[0].businessModel]||'')):'')+(prefs.project?' · '+(project.selectedOptions[0]?.textContent||'Project'):'');
  out.innerHTML='<h3 class="enterprise-scope">'+esc(fullScopeLabel)+' · '+y+'</h3>'+(prefs.project?'<p class="enterprise-empty-note">Project view: annual company and department goals remain at their own level. Compare approved secured project work with posted actual results.</p>':(annualRevenue===null&&annualCost===null)?'<p class="enterprise-empty-note">Approved annual totals are not yet available. Enter department goals in Annual Targets → Department Annual Budget. Company goals are calculated automatically.</p>':'')+(partialCompanyGoal?'<p class="enterprise-empty-note">Company annual goals are accumulated from approved department goals only. The displayed goal totals are partial until all department months are available; coverage and gap remain unavailable until complete.</p>':'')+'<div class="grid enterprise-tiles"><div class="kpi"><span>Annual revenue goal</span><strong>'+actualCash(annualRevenue)+'</strong></div><div class="kpi"><span>Secured revenue plan</span><strong>'+actualCash(securedRevenue)+'</strong></div><div class="kpi"><span>Secured coverage</span><strong>'+(pct===null?'—':pct.toFixed(1)+'%')+'</strong></div><div class="kpi"><span>Remaining revenue gap</span><strong>'+actualCash(gap)+'</strong></div><div class="kpi"><span>Actual cost · imported periods</span><strong>'+actualCash(actual)+'</strong></div></div>'
   +'<h3 class="enterprise-chart-heading">Monthly performance · Target vs Budget vs Actual</h3>'+dashboardCharts(perCompany,y)+costItemsTable(perCompany,!!prefs.project)+monthlyComparison(perCompany,y,!!prefs.project)
   +'<section class="panel"><h3>Financial coverage by lane</h3><div class="table"><table id="three-lane-summary"><thead><tr><th>Metric</th><th>Target</th><th>Budget</th><th>Actual</th></tr></thead><tbody>'
   +row('Revenue plan / Actual recognized revenue to date',annualRevenue,securedRevenue,recognizedToDate.value)+row('Verified recognized revenue · comparable periods',null,null,recognized.value)+row('Costs',annualCost,securedCost,actual)+row('Planned / comparable actual profit',sum(rs,'annualProfit'),sum(rs,'securedProfit'),profit.value)+row('Direct-sales ledger revenue',null,null,directSales.value)+row('Project recognized revenue · actual ledger',null,null,recognizedProjects.value)+row('Project invoice billing · separate source'+(billing!==null?' ('+billed.length+' of '+selected.length+' companies)':''),null,null,billing)+'</tbody></table></div><p class="muted">Target is the approved annual department goal; company goals roll up departments automatically. Budget is approved awarded-project budgets only. Actual recognized revenue to date includes open periods and may be partial; verified revenue and comparable profit include only confirmed observations. Invoice billing is not recognized revenue. '+esc(metricNote('Recognized revenue to date',recognizedToDate)+metricNote('Verified recognized revenue',recognized)+metricNote('Comparable profit',profit))+'</p></section>'
   +'<p id="enterprise-coverage" class="muted">'+(covered.length?'Actual includes '+covered.length+' of '+selected.length+' selected companies with '+covered.reduce((a,x)=>a+x.periods.size,0)+' covered company-months. Latest included import: '+esc(cutoff)+'. Each company may have a different cutoff.':'No usable actuals have been imported for this selection.')+'</p>'
   +'<div class="table"><table><thead><tr><th>Company</th><th>Annual revenue</th><th>Secured revenue</th><th>Actual cost · available periods</th><th>Source date</th><th>Covered months</th><th>Excluded budget references</th><th>Unresolved rows</th></tr></thead><tbody>'+perCompany.map(({c,r,amount,latest,periods})=>'<tr><th scope="row">'+esc(name(c))+'</th>'+cell(r?.totals?.annualRevenue)+cell(r?.totals?.securedRevenue)+cell(amount)+'<td>'+esc(latest||'Not imported')+'</td><td>'+periods.size+' / 12</td><td>'+esc(r?.counts?.excluded??'—')+'</td><td>'+esc(r?.totals?.unclassifiedRows??'—')+'</td></tr>').join('')+'</tbody></table></div>'
   +(notes.length?'<h3>Coverage and classification notes</h3><ul>'+notes.map(t=>'<li>'+esc(t)+'</li>').join('')+'</ul>':'');

 }
 q('enterprise-year').onchange=load;q('enterprise-company').onchange=e=>{prefs.company=e.target.value;prefs.companyChosen=true;prefs.department='';prefs.project='';load();};dept.onchange=e=>{prefs.department=e.target.value;prefs.project='';load();};project.onchange=e=>{prefs.project=e.target.value;load();};load();
}
async function importAccess(rpc,companies){
 // The directory derives this flag from the exact existing ERP access guard.
 // No mapping data is requested until Actual Cost Import is opened.
 return unique(companies).filter(c=>c.canImport===true||(c.canImport===undefined&&c.canFinance===true)).map(c=>({...c,finance:c.erpFinance===true||(c.erpFinance===undefined&&c.canFinance===true)}));
}
function actual(host,{rpc,companies}){
 const cs=unique(companies);if(prefs.company&&cs.some(c=>uid(c)===prefs.company))importCompany=prefs.company;else if(!cs.some(c=>uid(c)===importCompany))importCompany=cs[0]?uid(cs[0]):'';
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
 const cs=unique(companies),months=['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
 const requested=String(initial?.company??'');
 const state={company:cs.some(c=>uid(c)===requested)?requested:uid(cs[0]||{}),year:Number(initial?.year||prefs.year),kind:'department',department:String(initial?.department??'')};
 let epoch=0,dirty=false,busy=false,workspace=null;
 const moneyFormat=new Intl.NumberFormat('en-US',{minimumFractionDigits:0,maximumFractionDigits:0});
 const amount=v=>v==null?'—':moneyFormat.format(v);
 const approveLabel={draft:'Draft',returned:'Returned',submitted:'Pending approval',approved:'Approved'};
 host.innerHTML='<section class="panel annual-entry"><h2>'+(state.kind==='department'?'Department Annual Budget':'Company Annual Budget')+'</h2><div class="grid"><label class="field">Company<select id="baseline-company">'+cs.map(c=>opt(uid(c),name(c),state.company)).join('')+'</select></label><label class="field">Financial year<input id="baseline-year" type="number" min="2000" max="2100" step="1" value="'+esc(state.year)+'"></label><label class="field" id="baseline-department-field"'+(state.kind==='company'?' hidden':'')+'>Department<select id="baseline-department"></select></label></div><p id="baseline-status" role="status" aria-live="polite"></p><div id="baseline-editor"></div></section>';
 const $=id=>host.querySelector('#'+id),status=$('baseline-status'),editor=$('baseline-editor'),dept=$('baseline-department');
 const say=t=>{status.textContent=t;};
 const monthDate=i=>state.year+'-'+String(i+1).padStart(2,'0')+'-01';
 const matches=r=>String(r.departmentId??'')===state.department;
 function fillDepartments(ds,w){
  if(state.kind!=='department')return;
  // With full company scope, a single operating department is its company-wide
  // entry scope. Keep the real ID so existing goals and approvals remain intact.
  if(w.canCompany&&ds.length===1){
   state.department=String(ds[0].id);
   dept.innerHTML=opt(ds[0].id,'All Departments',state.department);
   dept.disabled=false;return;
  }
  if(state.department==='__company__'?!w.canCompany:!ds.some(d=>String(d.id)===state.department))state.department=w.canCompany?'__company__':ds.length===1?String(ds[0].id):'';
  dept.innerHTML=(w.canCompany?opt('__company__','All Departments',state.department):opt('','Select department',state.department))+ds.map(d=>opt(d.id,d.name+(d.canEdit||w.canFinance?'':' · View only'),state.department)).join('');
  dept.disabled=!ds.length&&!w.canCompany;
 }
 function seedDepartments(){const c=cs.find(c=>uid(c)===state.company);if(c&&Array.isArray(c.departments))fillDepartments(c.departments,c);else if(state.kind==='department'){dept.innerHTML=opt('','Loading authorized departments…','');dept.disabled=true;}}

 const canEditScope=w=>state.kind==='company'?!!(w.canFinance||w.canEditCompany):!!(w.canFinance||w.departments?.find(d=>String(d.id)===state.department)?.canEdit);
 function confirmDiscard(){return !dirty||confirm('Discard unsaved annual budget changes?');}
 function draw(w){
  const ds=w.departments||[];
  if(state.kind==='department'){
   fillDepartments(ds,w);
   if(!state.department){editor.innerHTML='<p>Select the department whose annual budget you want to prepare.</p>';return;}
  }else state.department='';
  const consolidated=state.department==='__company__';
  const source=(w.rows||[]).filter(r=>r.departmentId!=null&&r.status==='approved');
  const summed=new Map();
  if(consolidated)for(const r of source){const key=[r.kind,r.category,r.month].join('|'),a=summed.get(key)||{kind:r.kind,category:r.category,month:r.month,status:'approved',amount:0,departmentId:'__company__'};a.amount+=Number(r.amount);summed.set(key,a);}
  const rows=consolidated?[...summed.values()]:(w.rows||[]).filter(matches);
  const edit=!consolidated&&canEditScope(w);
  const categories=(w.categories||[]).filter(c=>c.key!=='revenue'&&(c.enabled!==false||rows.some(r=>r.kind==='cost'&&r.category===c.key)));
  const known=new Set(categories.map(c=>c.key));
  for(const r of rows)if(r.kind==='cost'&&!known.has(r.category)){known.add(r.category);categories.push({key:r.category,label:r.category,enabled:false});}
  const BC=window.ProjectBudgetBenchmarks,group=l=>BC?.group(l.key)||'legacy';
  categories.sort((a,b)=>{const rank=k=>{const i=BC?.order(k)??-1;return i<0?999:i;};return rank(a.key)-rank(b.key);});
  const lines=[{kind:'revenue',key:'revenue',label:'Revenue',enabled:true},...categories.map(c=>({...c,kind:'cost'})),{kind:'capital',key:'capital_asset_additions',label:'New Asset Additions (CAPEX)',enabled:true}];
  const index=new Map(rows.map(r=>[[r.kind,r.category,String(r.month).slice(0,10)].join('|'),r]));
  const data=lines.map(l=>({l,entries:months.map((_,i)=>index.get([l.kind,l.key,monthDate(i)].join('|')))}));
  const isFin=l=>l.key===BC?.byName.get('Finance / Other Costs')?.key;
  const tr=data.map(({l,entries},ri)=>{const financing=isFin(l);const ref=l.benchmark==null?null:Number(l.benchmark);const paired=entries.flatMap((r,i)=>r&&data[0].entries[i]?[{cost:Number(r.amount),rev:Number(data[0].entries[i].amount)}]:[]);const revenue=paired.reduce((n,r)=>n+r.rev,0),persisted=paired.length&&revenue>0?Math.round(10000*paired.reduce((n,r)=>n+r.cost,0)/revenue)/100:null;const savedRates=entries.filter(r=>r?.financeRate!=null).map(r=>Number(r.financeRate));const rate=financing?(savedRates.length?savedRates[0]:ref):(persisted??ref);return '<tr><th scope="row">'+esc(l.label)+'</th><td class="annual-benchmark">'+(ri===0?'100%':edit&&l.kind==='cost'&&l.enabled!==false?'<input type="number" data-rate="'+ri+'" '+(financing?'data-finance-rate aria-label="Annual financing rate (%)"':'aria-label="'+esc(l.label+' benchmark (%)')+'"')+' min="0" '+(financing?'max="1000" ':'')+'step="'+(financing?'.000001':'.01')+'" value="'+esc(rate??'')+'" title="'+(financing?'Annual interest rate; monthly cost is funded amount × annual rate ÷ 1200':'Cost share of revenue in months with entered amounts; editing applies the percentage to editable months only')+'">'+(financing?'<small>Annual %</small>':''):'<span data-rate-view="'+ri+'">—</span>')+'</td>'+entries.map((r,i)=>{
    const editable=edit&&(!r?l.enabled!==false:['draft','returned'].includes(r.status));
    const val=r?.amount??'';
    const title=r?(approveLabel[r.status]||r.status):'Not entered';
    const costInput='<input aria-label="'+esc(l.label+' · '+months[i])+'" data-row="'+ri+'" data-month="'+i+'" type="number" min="0" max="9999999999999999.99" step=".01" value="'+esc(val)+'" '+(!editable||financing?'readonly aria-readonly="true"':'')+' title="'+esc(title)+'"'+(r?' data-status="'+esc(r.status)+'"':'')+'>';
    if(financing&&!consolidated&&edit)return '<td class="annual-financing-cell"><input type="number" min="0" max="9999999999999999.99" step=".01" aria-label="Funded amount · '+months[i]+'" placeholder="Funding" data-funded="'+i+'" value="'+esc(r?.fundingBasis??'')+'" '+(!editable?'readonly aria-readonly="true"':'')+' title="'+esc(editable?'Actual funded balance for this month (SAR)':title)+'">'+costInput+'</td>';
    return '<td>'+costInput+'</td>';
   }).join('')+'<td class="annual-line-total" data-total-row="'+ri+'">—</td></tr>';});
  const totalsRow=(label,kind)=>'<tr class="annual-total" data-total-group="'+kind+'"><th scope="row">'+label+'</th><td data-total-rate="'+kind+'">—</td>'+months.map((_,i)=>'<td data-total-kind="'+kind+'" data-month-total="'+i+'">—</td>').join('')+'<td data-year-total="'+kind+'">—</td></tr>';
  const section=label=>'<tr class="annual-group"><th colspan="15">'+label+'</th></tr>';
  const directIndices=data.flatMap((d,i)=>i&&d.l.kind==='cost'&&group(d.l)==='direct'?[i]:[]);
  const overheadIndices=data.flatMap((d,i)=>i&&d.l.kind==='cost'&&group(d.l)==='overhead'?[i]:[]);
  const legacyIndices=data.flatMap((d,i)=>i&&d.l.kind==='cost'&&group(d.l)==='legacy'?[i]:[]);
  const body=tr[0]+section('Direct operating costs')+directIndices.map(i=>tr[i]).join('')+totalsRow('Total direct costs','direct')+totalsRow('Gross profit','gross')+section('Overhead costs')+overheadIndices.map(i=>tr[i]).join('')+totalsRow('Total overhead costs','overhead')+(legacyIndices.length?section('Other / historical costs')+legacyIndices.map(i=>tr[i]).join(''):'')+totalsRow('Total costs','cost')+totalsRow('Accounting profit / (loss)','profit')+section('Capital investments · not a P&L expense')+tr[data.findIndex(d=>d.l.kind==='capital')];
  const submitted=rows.filter(r=>r.status==='submitted'),drafts=rows.filter(r=>['draft','returned'].includes(r.status));
  const countText=rows.length?rows.length+' saved monthly amounts · '+drafts.length+' draft/returned · '+submitted.length+' pending · '+rows.filter(r=>r.status==='approved').length+' approved':'No saved amounts for this selection.';
  editor.innerHTML='<p class="muted">'+(consolidated?'All Departments: approved department targets are consolidated automatically. Choose one department to add or revise its targets.':'Enter revenue and costs in SAR for January–December. Amounts display as whole SAR; focus a cell to edit the exact value. Enter an amount to update its cost percentage automatically; edit a percentage to recalculate its editable months from monthly revenue. Apply benchmarks fills empty cells (or updates draft amounts if selected). Financing uses funded balance and annual interest, not revenue. Approved and submitted amounts stay locked. Leave unknown values blank; enter 0 for a confirmed zero. * Profit based on entered costs only.')+'</p><form id="baseline-grid-form" novalidate><div class="table annual-budget-grid"><table><thead><tr><th scope="col">Budget item</th><th scope="col">Benchmark %</th>'+months.map(m=>'<th scope="col">'+m+'</th>').join('')+'<th scope="col">Year total</th></tr></thead><tbody>'+body+'</tbody></table></div><p class="muted">'+esc(countText)+'</p><div class="actions">'+(edit?'<label><input type="checkbox" id="baseline-update-rates"> Update draft amounts</label><button type="button" id="baseline-apply-rates">Apply benchmarks</button><button type="submit" class="primary" id="baseline-save">Save draft</button>':'')+(edit&&drafts.length?'<button type="button" id="baseline-submit">Submit for approval</button>':'')+(w.canFinance&&submitted.length?'<button type="button" id="baseline-approve">Approve pending</button><button type="button" id="baseline-return">Return pending</button>':'')+'<button type="button" id="annual-template-download"'+(consolidated?' disabled':'')+'>Download Excel Template</button><button type="button" id="annual-approved-download"'+(consolidated?' disabled':'')+'>Download Approved Budget</button></div><p id="baseline-save-status" class="annual-save-status" role="status" aria-live="polite" hidden></p></form>';
  if(!edit&&!consolidated)say('View only: your role may not enter this budget.');
  const f=$('baseline-grid-form'),ins=[...f.querySelectorAll('input[data-row]')];
  function saveNotice(message,type='info'){
   say(message);
   const notice=$('baseline-save-status');
   if(notice){notice.hidden=false;notice.dataset.tone=type;notice.textContent=message;}
  }
  const notSaved=reason=>saveNotice('Draft not saved. '+reason,'error');
  async function downloadAnnual(approved){
   if(busy||consolidated)return;
   const company=state.company,department=state.department,year=state.year;
   const button=$('annual-'+(approved?'approved':'template')+'-download');
   button.disabled=true;try{
    if(typeof window.ensureBudgetExcel==='function')await window.ensureBudgetExcel();
    if(!window.ExcelJS||!window.ProjectBudgetAnnualExcel)throw Error('Excel library unavailable.');
    const fresh=approved?await rpc('project_budget_baseline_workspace',{p_company:company,p_year:year}):w;
    if(!f.isConnected||state.company!==company||state.department!==department||state.year!==year)return;
    const selectedDept=fresh.departments?.find(d=>String(d.id)===department);
    if(!selectedDept)throw Error('Department access is no longer available.');
    const companyName=name(cs.find(c=>uid(c)===company)||{}),departmentName=selectedDept.name;
    const book=window.ProjectBudgetAnnualExcel.build(window.ExcelJS,{company,department,year,companyName,departmentName,workspace:fresh,rows:fresh.rows||[],approved});
    const safe=x=>String(x).replace(/[^a-zA-Z0-9 _.-]/g,'_').trim();
    await window.ProjectBudgetAnnualExcel.download(book,(approved?'Approved-Annual-Budget-':'Annual-Targets-Template-')+safe(companyName)+'-'+safe(departmentName)+'-'+year+'.xlsx');
    saveNotice(approved?'Approved department budget downloaded.':'Annual Targets template downloaded.','success');
   }catch(e){saveNotice(e.message||'Excel download failed.','error');}finally{if(button.isConnected&&!busy)button.disabled=false;}
  }
  $('annual-template-download').onclick=()=>downloadAnnual(false);
  $('annual-approved-download').onclick=()=>downloadAnnual(true);
  // Keep the original number input for validation, accessibility, precision and persistence.
  // The overlay formats only its non-focused presentation; focusing reveals the exact value.
  const moneyDisplays=new Map();
  function refreshMoneyDisplay(el){
   const view=moneyDisplays.get(el);if(!view)return;
   const v=el.value;view.textContent=v!==''&&Number.isFinite(Number(v))?amount(Number(v)):'';
  }
  function addMoneyDisplay(el){
   const wrap=document.createElement('span');wrap.className='annual-money-field';
   const view=document.createElement('span');view.className='annual-money-display';view.setAttribute('aria-hidden','true');
   el.before(wrap);wrap.append(el,view);moneyDisplays.set(el,view);
   el.addEventListener('input',()=>refreshMoneyDisplay(el));
   el.addEventListener('blur',()=>refreshMoneyDisplay(el));refreshMoneyDisplay(el);
  }
  f.querySelectorAll('input[data-row],input[data-funded]').forEach(addMoneyDisplay);
  const cells=new Map(ins.map(e=>[e.dataset.row+'|'+e.dataset.month,e]));
  const financeIndex=data.findIndex(d=>isFin(d.l));const fundingInputs=[...f.querySelectorAll('[data-funded]')];const annualRate=f.querySelector('[data-finance-rate]');const changedFunding=new Set();let financingSource=null,forecastStale=false;const savedFinanceModel=window.ProjectBudgetAnnualFinancing&&data[financeIndex]?.entries.some(r=>window.ProjectBudgetAnnualFinancing.parseSourceRef(r?.sourceRef));
  const value=(ri,i)=>{const v=cells.get(ri+'|'+i)?.value;return v===''||v==null||!Number.isFinite(Number(v))?null:Number(v);};
  const tally=vs=>{const provided=vs.filter(v=>v!==null);return provided.length?provided.reduce((a,v)=>a+v,0):null;};
  const moneyCell=(sel,v)=>{f.querySelector(sel).textContent=amount(v);};
  // Older browsers without CSS field-sizing still size numeric fields to their current values.
  const nativeContentSizing=window.CSS?.supports('field-sizing','content');
  function resizeAnnualInputs(){
   if(nativeContentSizing)return;
   f.querySelectorAll('.annual-budget-grid input').forEach(el=>{
    el.style.setProperty('--annual-input-ch',String(Math.max(5,(el.value||el.placeholder||'').length+1)));
   });
  }
  // Derive an effective rate only from months that have both cost and revenue.
  // Do not replace the reference percentage when there is not yet a comparable amount.
  function syncCostRate(ri){
   const rate=f.querySelector('[data-rate="'+ri+'"]');
   if(!rate||ri===financeIndex||data[ri].l.kind!=='cost')return;
   let cost=0,revenue=0,paired=0;
   for(let i=0;i<12;i++){const c=value(ri,i),r=value(0,i);if(c!==null&&r!==null){cost+=c;revenue+=r;paired++;}}
   if(paired&&revenue>0)rate.value=String(Math.round(10000*cost/revenue)/100);
  }
  function applyCostRate(rate,onlyEmpty=false){
   if(rate.value===''||!rate.checkValidity())return 0;
   const ri=Number(rate.dataset.rate),pct=Number(rate.value);
   if(ri===financeIndex||data[ri].l.kind!=='cost'||!Number.isFinite(pct)||pct<0)return 0;
   let n=0;
   // Validate the complete set before changing it; never change approved/submitted values.
   const updates=[];
   for(let i=0;i<12;i++){
    const el=cells.get(ri+'|'+i),r=value(0,i);
    if(!el||el.readOnly||(onlyEmpty&&el.value!=='')||r===null)continue;
    const next=(Math.round(r*pct)/100).toFixed(2);
    if(!Number.isFinite(Number(next))||Number(next)>Number(el.max))return 0;
    if(el.value!==next)updates.push([el,next]);
   }
   for(const [el,next] of updates){el.value=next;n++;}
   if(n){dirty=true;if(savedFinanceModel||financingSource)forecastStale=true;}
   return n;
  }
  function calculate(){
   moneyDisplays.forEach((_,el)=>refreshMoneyDisplay(el));
   resizeAnnualInputs();
   const years=data.map((_,ri)=>tally(months.map((_,i)=>value(ri,i))));
   const ratio=(v,r)=>v==null||r==null||r===0?'—':(100*v/r).toFixed(1)+'%';
   data.forEach((_,ri)=>{moneyCell('[data-total-row="'+ri+'"]',years[ri]);const k=f.querySelector('[data-rate-view="'+ri+'"]');if(k){const rates=[...new Set(data[ri].entries.filter(r=>r?.financeRate!=null).map(r=>Number(r.financeRate)))];k.textContent=data[ri].l.kind==='capital'?'—':ri===financeIndex?(rates.length===1?rates[0]+'% annual':'—'):ratio(years[ri],years[0]);}});
   const rev=months.map((_,i)=>value(0,i)),indices=data.flatMap((d,i)=>i&&d.l.kind==='cost'?[i]:[]);
   const sumIndices=(a,i)=>tally(a.map(j=>value(j,i)));
   const complete=(a,i)=>a.every(j=>data[j].l.enabled===false||value(j,i)!==null);
   const totals={
    direct:months.map((_,i)=>sumIndices(directIndices,i)),
    overhead:months.map((_,i)=>sumIndices(overheadIndices,i)),
    cost:months.map((_,i)=>sumIndices(indices,i)),
    gross:months.map((_,i)=>rev[i]===null||sumIndices(directIndices,i)===null?null:rev[i]-sumIndices(directIndices,i)),
    profit:months.map((_,i)=>rev[i]===null||sumIndices(indices,i)===null?null:rev[i]-sumIndices(indices,i))
   };
   for(const [k,vs] of Object.entries(totals)){
    const profitRow=k==='gross'||k==='profit',basis=k==='gross'?directIndices:indices;
    for(let i=0;i<12;i++){const e=f.querySelector('[data-total-kind="'+k+'"][data-month-total="'+i+'"]');const partial=profitRow&&vs[i]!==null&&!complete(basis,i);e.textContent=amount(vs[i])+(partial?' *':'');e.title=partial?'Provisional: some cost estimates are not entered.':'';}
    const v=profitRow&&!vs.every(x=>x!==null)?null:tally(vs);
    const ye=f.querySelector('[data-year-total="'+k+'"]'),partialYear=profitRow&&v!==null&&months.some((_,i)=>!complete(basis,i));ye.textContent=amount(v)+(partialYear?' *':'');ye.title=partialYear?'Provisional: some cost estimates are not entered.':'';f.querySelector('[data-total-rate="'+k+'"]').textContent=ratio(v,years[0]);
   }
  }
  function computeFin(el){const i=Number(el.dataset.funded);if(el.readOnly)return;const cost=cells.get(financeIndex+'|'+i),r=annualRate?.value;if(!cost||!annualRate)return;const raw=el.value;if(raw===''||r===''){cost.value='';changedFunding.add(i);dirty=true;calculate();return;}if(!el.checkValidity()||!annualRate.checkValidity())return;cost.value=(Math.round(Number(raw)*Number(r)/12)/100).toFixed(2);changedFunding.add(i);dirty=true;calculate();}
  fundingInputs.forEach(el=>el.oninput=()=>{resizeAnnualInputs();financingSource=null;forecastStale=false;computeFin(el);});
  if(annualRate)annualRate.oninput=()=>{financingSource=null;forecastStale=false;for(const el of fundingInputs)if(el.value!=='')computeFin(el);calculate();};
  ins.forEach(el=>el.oninput=()=>{
   dirty=true;const ri=Number(el.dataset.row);
   if(ri!==financeIndex&&(financingSource||savedFinanceModel))forecastStale=true;
   if(ri===0)data.forEach((_,j)=>syncCostRate(j));else syncCostRate(ri);
   calculate();
  });
  f.querySelectorAll('[data-rate]:not([data-finance-rate])').forEach(el=>{
   el.oninput=()=>{applyCostRate(el);calculate();};
   el.onchange=()=>{syncCostRate(Number(el.dataset.rate));calculate();};
  });calculate();
  if($('baseline-apply-rates'))$('baseline-apply-rates').onclick=()=>{
   if(busy||!f.reportValidity())return;
   let n=0;const update=$('baseline-update-rates')?.checked===true;
   for(const rate of f.querySelectorAll('[data-rate]:not([data-finance-rate])'))n+=applyCostRate(rate,!update);
   if(n){dirty=true;if(savedFinanceModel||financingSource)forecastStale=true;calculate();}say(n?n+' monthly cost cells calculated. Review and save draft.':'No eligible empty cost cells. Enter monthly revenue first.');
  };
  // Financing is intentionally a separate study, not an extra cash line in annual targets.
  const model=window.ProjectBudgetAnnualFinancing;let applyForecast=null;
  if(!consolidated&&financeIndex>=0&&model){
   const previous=data[financeIndex].entries.map(r=>model.parseSourceRef(r?.sourceRef)).find(Boolean);
   const panel=document.createElement('details');panel.className='annual-finance-analysis';panel.open=!!previous;
   panel.innerHTML='<summary>Financing Analysis · cash gap and repayment</summary><p class="muted">Forecast from entered revenue and cash costs; depreciation and financing expense are excluded from operating cash payments. New asset additions are separate capital cash outflows. Principal is a cash movement, not a cost. Repayment begins when accumulated operating cash before funding recovers, over three months.</p><div class="grid"><label>Opening cash (SAR)<input id="finance-opening" type="number" min="0" step=".01" value="'+esc(previous?.openingCash??0)+'"></label><label>Collection lag (months)<input id="finance-collection-lag" type="number" min="0" max="12" step="1" value="'+esc(previous?.collectionLag??'')+'" placeholder="e.g. 2"></label><label>Payment lag (months)<input id="finance-payment-lag" type="number" min="0" max="12" step="1" value="'+esc(previous?.paymentLag??0)+'"></label><label>Annual financing expense target (SAR)<input id="finance-target" type="number" min="0" step=".01" value="'+esc(previous?.targetInterest??'')+'" placeholder="Optional; derive annual rate"></label></div><div class="actions"><button type="button" id="finance-preview">Calculate financing</button>'+(edit?'<button type="button" id="finance-apply">Apply to draft financing costs</button>':'')+'</div><p id="finance-status" role="status"></p><div id="finance-results"></div>';
   f.querySelector('.annual-budget-grid').insertAdjacentElement('afterend',panel);
   panel.querySelectorAll('#finance-opening,#finance-target').forEach(addMoneyDisplay);
   if(!edit)panel.querySelectorAll('input').forEach(x=>x.readOnly=true);
   const fp=id=>panel.querySelector('#'+id),target=fp('finance-target'),out=fp('finance-results'),fstatus=fp('finance-status');
   const calculateForecast=(apply=false)=>{
    try{
     if(!fp('finance-collection-lag').value||[...panel.querySelectorAll('input')].some(e=>!e.checkValidity()))throw Error('Enter the collection lag and valid financing assumptions.');
     const revenue=months.map((_,i)=>value(0,i));if(revenue.some(v=>v===null))throw Error('Enter all 12 monthly revenue goals, including confirmed zeros.');
     const cashLines=data.flatMap((d,j)=>j&&j!==financeIndex&&d.l.key!=='assets'?[j]:[]);
     const costs=months.map((_,i)=>cashLines.reduce((sum,j)=>sum+(value(j,i)??0),0));
     const missing=cashLines.some(j=>months.some((_,i)=>value(j,i)===null));
     const cfg={year:state.year,revenue,cashCosts:costs,openingCash:fp('finance-opening').value,collectionLag:Number(fp('finance-collection-lag').value),paymentLag:Number(fp('finance-payment-lag').value),targetInterest:target.value,annualRate:annualRate?.value??data[financeIndex].entries.find(r=>r?.financeRate!=null)?.financeRate};
     const r=model.forecast(cfg);
     const card=(title,v)=>'<div class="kpi"><span>'+title+'</span><strong>'+esc(v)+'</strong></div>';
     out.innerHTML='<div class="kpi-grid annual-finance-kpis">'+card('Operating cash gap',amount(r.peakGap)+' SAR')+card('Funding required incl. interest',amount(r.peakFunding)+' SAR')+card('Funding as % of annual revenue',r.fundingShare==null?'—':r.fundingShare.toFixed(2)+'%')+card('Annual financing rate',r.rate.toFixed(4)+'%')+card('Annual finance expense',amount(r.annualInterest)+' SAR')+card('Repayment start',r.recoveryMonth||'Not recovered')+'</div><p class="muted">A rate derived from an expense target is an implied planning rate, not a lender quotation. '+(missing?'Missing budget amounts are not included; this is a partial forecast. ':'')+(r.repaymentShortfall>0||r.outstanding>0?'Warning: the three-month repayment is not fully covered by projected cash.':'Projected repayment is covered by the modeled cash balance.')+'</p><details><summary>Monthly cash and repayment schedule</summary><div class="table"><table><thead><tr><th>Month</th><th>Collections</th><th>Operating payments</th><th>Cash before financing (cumulative)</th><th>Funding drawn</th><th>Interest</th><th>Principal due</th><th>Principal paid</th><th>Outstanding principal</th><th>Closing cash</th></tr></thead><tbody>'+r.rows.map(x=>'<tr><th>'+esc(x.date)+'</th>'+[x.receipts,x.payments,x.cumulativeBeforeFinancing,x.draw,x.interest,x.scheduledRepayment,x.repayment,x.closingPrincipal,x.closingCash].map(v=>'<td>'+esc(amount(v))+'</td>').join('')+'</tr>').join('')+'</tbody></table></div></details>';
     fstatus.textContent='';
     if(apply){
      if(!edit||!annualRate||fundingInputs.length!==12||fundingInputs.some(e=>e.readOnly))throw Error('All financing months must be editable drafts before applying this schedule.');
      annualRate.value=r.rate.toFixed(6);
      for(const el of fundingInputs){const i=Number(el.dataset.funded);el.value=r.rows[i].fundingBasis.toFixed(2);cells.get(financeIndex+'|'+i).value=r.rows[i].interest.toFixed(2);changedFunding.add(i);}
      financingSource=model.sourceRef(cfg);forecastStale=false;dirty=true;calculate();fstatus.textContent='Calculated financing amounts applied to draft. Save draft to keep the forecast assumptions.';
     }
     return true;
    }catch(error){fstatus.textContent=error.message;return false;}
   };
   applyForecast=()=>{
    panel.open=true;
    const ok=calculateForecast(true);
    return {ok,reason:ok?'':fstatus.textContent};
   };
   fp('finance-preview').onclick=()=>calculateForecast(false);if(fp('finance-apply'))fp('finance-apply').onclick=()=>calculateForecast(true);
   if(previous)calculateForecast(false);panel.querySelectorAll('input').forEach(e=>e.oninput=()=>{if(previous||financingSource)forecastStale=true;});
  }
  function setBusy(v){busy=v;f.querySelectorAll('button').forEach(b=>b.disabled=v||(consolidated&&b.id.startsWith('annual-')&&b.id.endsWith('-download')));$('baseline-company').disabled=v;$('baseline-year').disabled=v;dept.disabled=v;}
  f.onsubmit=async e=>{
   e.preventDefault();
   if(busy)return;
   if(!edit){notSaved('Your role cannot edit this budget.');return;}
   const invalid=[...f.querySelectorAll('input')].find(el=>!el.checkValidity());
   if(invalid){
    const label=invalid.getAttribute('aria-label')||invalid.closest('label')?.textContent.trim()||'Budget input';
    notSaved(label+': '+invalid.validationMessage);
    const details=invalid.closest('details');if(details)details.open=true;
    invalid.reportValidity();return;
   }
   if(forecastStale){
    // Recalculate an active saved/applied model before saving changed plan amounts.
    // If the assumptions cannot support it, retain every edit and show the exact blocker.
    const result=applyForecast?.();
    if(!result?.ok){notSaved('Financing must be recalculated. '+(result?.reason||'Review Financing Analysis.'));return;}
   }
   const payload=[];
   for(const input of ins){const ri=Number(input.dataset.row),i=Number(input.dataset.month),{l,entries}=data[ri],prior=entries[i];const v=input.value;
    if(isFin(l)){
      if(!changedFunding.has(i))continue;
      const funded=fundingInputs.find(el=>Number(el.dataset.funded)===i);
      if(!funded||funded.readOnly)continue;
      if(funded.value===''||annualRate?.value===''||v===''){notSaved('Enter a funded amount and annual financing rate, including 0 when intentional.');return;}
      payload.push({...(prior?{id:prior.id,version:prior.version,sourceRef:prior.sourceRef||''}:{}),departmentId:state.department,kind:l.kind,category:l.key,month:monthDate(i),amount:v,fundingBasis:funded.value,financeRate:annualRate.value,...(financingSource?{sourceRef:financingSource}:window.ProjectBudgetAnnualFinancing?.parseSourceRef(prior?.sourceRef)?{sourceRef:'Manual funding estimate'}:{})});continue;
    }
    if(input.readOnly)continue;
    if(v===''){if(prior){notSaved(l.label+' · '+months[i]+': a saved amount cannot be removed by leaving it blank. Enter a replacement amount, including 0 if intentional.');input.focus();return;}continue;}
    if(prior&&Number(prior.amount)===Number(v))continue;
    payload.push({...(prior?{id:prior.id,version:prior.version}:{}),departmentId:state.department||null,kind:l.kind,category:l.key,month:monthDate(i),amount:v});
   }
   if(!payload.length){saveNotice('No new or changed amounts to save. Existing draft retained.');return;}
   setBusy(true);saveNotice('Saving draft…');
   try{
    await rpc('project_budget_baseline_save',{p_company:state.company,p_year:state.year,p_rows:payload,p_force_draft:true});
    dirty=false;const loaded=await load();
    saveNotice(loaded?'Annual budget draft saved. Submit when ready.':'Annual budget draft saved, but the refresh failed. Use Retry loading annual budget to verify.','success');
   }catch(err){saveNotice('Save could not be confirmed. '+(err.message||'The request failed.')+' Your edits remain on this page.','error');}
   finally{if(f.isConnected)setBusy(false);else{busy=false;$('baseline-company').disabled=false;$('baseline-year').disabled=false;dept.disabled=false;}}
  };
  async function action(which,items){
   if(busy)return;if(dirty){saveNotice('Save your changes before submitting or approving.','error');return;}
   let reason='';if(which==='return'){reason=prompt('Reason for returning pending annual amounts');if(!reason?.trim())return;}
   setBusy(true);try{await rpc('project_budget_baseline_scope_action',{p_company:state.company,p_year:state.year,p_department:state.department?Number(state.department):null,p_rows:items.map(r=>({id:r.id,version:r.version})),p_action:which,p_reason:reason});dirty=false;await load();say('Annual budget action completed.');}catch(err){say(err.message||'Action failed.');}finally{if(f.isConnected)setBusy(false);else{busy=false;$('baseline-company').disabled=false;$('baseline-year').disabled=false;dept.disabled=false;}}
  }
  if($('baseline-submit'))$('baseline-submit').onclick=()=>action('submit',drafts);
  if($('baseline-approve'))$('baseline-approve').onclick=()=>action('approve',submitted);
  if($('baseline-return'))$('baseline-return').onclick=()=>action('return',submitted);
  if(edit&&!consolidated&&state.kind==='department'&&window.ProjectBudgetCombined){const combined=document.createElement('section');combined.id='baseline-combined-import';editor.append(combined);window.ProjectBudgetCombined.mount(combined,{rpc,company:state.company,year:state.year,workspace:w,canCreateProject,initialDepartment:state.department,onSaved:async()=>{dirty=false;await load();say('Department workbook drafts saved.');}});}
 }
 async function load(){
  const controller=beginRead(),mark=++epoch;editor.replaceChildren();say('Loading annual budget…');
  try{const w=await rpc('project_budget_baseline_workspace',{p_company:state.company,p_year:state.year},controller.signal);if(!editor.isConnected||mark!==epoch)return false;workspace=w;say('');draw(w);return true;}
  catch(err){if(mark===epoch&&editor.isConnected&&!controller.signal.aborted){say(err.message||'Annual budget not available.');const retry=document.createElement('button');retry.textContent='Retry loading annual budget';retry.onclick=load;editor.append(retry);}return false;}
 }
 $('baseline-company').onchange=e=>{if(busy||!confirmDiscard()){e.target.value=state.company;return;}dirty=false;state.company=e.target.value;state.department='';workspace=null;seedDepartments();load();};
 $('baseline-year').onchange=e=>{const y=Number(e.target.value);if(busy||!Number.isInteger(y)||y<2000||y>2100||!confirmDiscard()){e.target.value=state.year;return;}dirty=false;state.year=y;workspace=null;load();};
 dept.onchange=e=>{if(busy||!confirmDiscard()){e.target.value=state.department;return;}dirty=false;state.department=e.target.value;if(workspace){say('');draw(workspace);}else say('Loading annual budget…');};
 if(cs.length){seedDepartments();load();}else{say('No authorized companies were returned. Annual budget access must be checked.');$('baseline-company').disabled=true;dept.disabled=true;}
}
function register(host,{rpc,companies,openPlan}){
 const cs=unique(companies);host.innerHTML='<h3>Company, department and sales plans</h3><div class="grid"><label class="field">Financial year<input id="combined-register-year" type="number" min="2000" max="2100" value="'+prefs.year+'"></label><label class="field">Company<select id="combined-register-company">'+opt('','All authorized companies',prefs.company)+cs.map(c=>opt(uid(c),name(c),prefs.company)).join('')+'</select></label></div><div id="combined-register-plans" role="status"></div>';
 const y=host.querySelector('input'),sel=host.querySelector('select'),out=host.querySelector('#combined-register-plans');let tick=0;
 async function load(){const t=++tick,year=Number(y.value);if(!Number.isInteger(year)||year<2000||year>2100){out.textContent='Choose a valid year.';return;}
  out.textContent='Loading authorized annual plans…';const controller=beginRead(),data=[];for(const c of cs.filter(c=>!sel.value||sel.value===uid(c))){if(!out.isConnected||tick!==t||controller.signal.aborted)return;const w=await rpc('project_budget_annual_workspace',{p_company:uid(c),p_year:year},controller.signal).catch(()=>null);if(!out.isConnected||tick!==t||controller.signal.aborted)return;const baseline=await rpc('project_budget_baseline_workspace',{p_company:uid(c),p_year:year},controller.signal).catch(()=>null);data.push({c,w,baseline});}if(!out.isConnected||tick!==t||controller.signal.aborted)return;
  const rows=data.flatMap(({c,w,baseline})=>[...(w?.plans||[]),...(w?.directSalesPlans||w?.salesPlans||[])].map(r=>({c,w,r})).concat((baseline?.rows||[]).filter(r=>r.departmentId!=null).map(r=>({c,w:baseline,r:{...r,kind:'baseline_'+r.kind}}))));
  const listed=[...new Map(rows.map(x=>[[uid(x.c),x.r.kind,x.r.id??x.r.reference??x.r.departmentId].join(':'),x])).values()];
  out.innerHTML=(data.some(x=>!x.w)?'<p>Some annual plans could not be loaded.</p>':'')+(listed.length?'<div class="table"><table><thead><tr><th>Company</th><th>Plan</th><th>Department or reference</th><th>Status</th><th></th></tr></thead><tbody>'+listed.map(({c,w,r},i)=>'<tr><td>'+esc(name(c))+'</td><td>'+esc(({company_overhead:'Company G&A',department_overhead:'Department G&A',sales_revenue:'Direct Sales Revenue',sales_cost:'Direct Sales Cost',baseline_revenue:'Annual baseline · Revenue',baseline_cost:'Annual baseline · Cost'})[r.kind]||r.kind||'Direct Sales')+'</td><td>'+esc(r.reference||r.salesReference||w.departments?.find(d=>String(d.id)===String(r.departmentId))?.name||'Company-wide')+'</td><td>'+esc(r.status||'—')+'</td><td><button type="button" data-plan-open="'+i+'">Open</button></td></tr>').join('')+'</tbody></table></div>':'<p>No annual plans found in this scope.</p>');
  out.querySelectorAll('[data-plan-open]').forEach(b=>b.onclick=()=>{const {c,r}=listed[Number(b.dataset.planOpen)];openPlan({company:uid(c),year,department:r.departmentId,tab:r.kind?.startsWith('baseline_')?'baseline':r.kind?.includes('sales')||r.salesReference?'sales':'overheads',planId:r.id});});
 }y.onchange=sel.onchange=load;load();
}
window.BudgetPortalNext={dashboard,actual,register,importAccess,baseline,coverageDetail,cancel,scope:()=>({...prefs})};
})();
