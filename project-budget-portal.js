(()=>{'use strict';
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const opt=(v,t,s)=>'<option value="'+esc(v)+'"'+(String(v)===String(s)?' selected':'')+'>'+esc(t)+'</option>';
const uid=c=>String(c.company_id??c.id??'');
const name=c=>c.company_name||c.name||c.label||uid(c);
const yearNow=()=>new Date().getFullYear();
const cash=x=>x==null?'Not available':new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR'}).format(x);
const finite=x=>x!=null&&x!==''&&Number.isFinite(Number(x));
let prefs={year:yearNow(),company:'',department:''},importCompany='';
const unique=cs=>[...new Map((cs||[]).filter(uid).map(c=>[uid(c),c])).values()];
const complete=(r,y)=>new Set((r.coverage||[]).filter(x=>x.closed===true&&String(x.month).startsWith(String(y)+'-')).map(x=>String(x.month).slice(0,7))).size===12;
const sum=(rs,k,p=()=>true)=>rs.length&&rs.every(r=>r&&p(r)&&finite(r.totals?.[k]))?rs.reduce((a,r)=>a+Number(r.totals[k]),0):null;
function monthlyChart(source,year){
 const keys=Array.from({length:12},(_,i)=>String(year)+'-'+String(i+1).padStart(2,'0'));
 const monthNames=['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
 const rows=keys.map((month,i)=>{
  const rs=source.map(x=>({x,m:(x.r?.monthly||[]).find(z=>String(z.month).slice(0,7)===month)}));
  const strict=k=>rs.length&&rs.every(({m})=>finite(m?.[k]))?rs.reduce((v,{m})=>v+Number(m[k]),0):null;
  const actuals=rs.filter(({x,m})=>x.periods.has(month)&&finite(m?.actual));
  return {name:monthNames[i],budgeted:strict('budgeted'),target:strict('target'),actual:actuals.length?actuals.reduce((v,{m})=>v+Number(m.actual),0):null,count:actuals.length};
 });
 const values=rows.flatMap(r=>['budgeted','target','actual'].map(k=>r[k]).filter(finite));
 if(!values.length)return '<section class="panel enterprise-chart"><h3>Monthly cost performance</h3><p>No monthly values available for this selection.</p></section>';
 const lo=Math.min(0,...values),hi=Math.max(1,...values),y=v=>20+(hi-v)/(hi-lo)*150,zero=y(0);
 const series=[['budgeted','#315b86','Budgeted'],['target','#09866c','Target'],['actual','#c77920','ERP actual']];
 const bars=rows.map((r,i)=>{const x=63+i*57;const columns=series.map(([k,color,label],j)=>{
   if(!finite(r[k]))return '';
   const v=r[k],yy=y(v);return '<rect x="'+(x+j*14)+'" y="'+Math.min(zero,yy)+'" width="12" height="'+Math.max(0.9,Math.abs(zero-yy))+'" fill="'+color+'"'+(k==='actual'&&r.count<source.length?' opacity=".65"':'')+'><title>'+esc(r.name+' · '+label+' · '+cash(v)+(k==='actual'?' · '+r.count+' of '+source.length+' companies':''))+'</title></rect>';
  }).join('');
  return columns+'<text x="'+(x+20)+'" y="190" text-anchor="middle" font-size="11">'+r.name+'</text>'+(r.actual===null?'<text x="'+(x+34)+'" y="'+Math.max(12,zero-4)+'" fill="#8a5017" font-size="10">—</text>':'');
 }).join('');
 const tick=v=>new Intl.NumberFormat('en',{notation:'compact',maximumFractionDigits:1}).format(v);
 return '<section class="panel enterprise-chart"><h3>Monthly cost performance</h3><div class="enterprise-legend">'+series.map(([k,c,label])=>'<span><i style="background:'+c+'"></i>'+label+'</span>').join('')+'</div><div class="table"><svg viewBox="0 0 760 200" role="img" aria-label="Monthly budgeted, target and ERP actual costs" style="width:100%;min-width:650px"><text x="8" y="12" font-size="10">SAR</text><text x="8" y="24" font-size="11">'+tick(hi)+'</text><text x="8" y="'+(zero+4)+'" font-size="10">0</text><line x1="56" x2="752" y1="'+zero+'" y2="'+zero+'" stroke="#8799ab"/>'+bars+'</svg></div><p class="muted">Actual bars reflect imported periods only; a dash means unavailable. Hover a bar for exact amount and number of covered companies; lighter actual bars mean partial company coverage.</p></section>';
}
function dashboard(host,{rpc,companies}){
 const cs=unique(companies);if(!cs.some(x=>uid(x)===prefs.company)){prefs.company='';prefs.department='';}
 host.innerHTML='<section class="panel budget-enterprise"><h2>Budget Dashboard</h2><p class="muted">Approved budgets and reported ERP results across authorized companies.</p><div class="grid"><label class="field">Financial year<input id="enterprise-year" type="number" min="2000" max="2100" value="'+prefs.year+'"></label><label class="field">Company<select id="enterprise-company">'+opt('','All authorized companies',prefs.company)+cs.map(c=>opt(uid(c),name(c),prefs.company)).join('')+'</select></label><label class="field">Department<select id="enterprise-department"></select></label></div><p id="enterprise-status" role="status"></p><div id="enterprise-results"></div></section>';
 const q=id=>host.querySelector('#'+id),status=q('enterprise-status'),out=q('enterprise-results'),dept=q('enterprise-department');let epoch=0;
 async function load(){const token=++epoch,y=Number(q('enterprise-year').value);if(!Number.isInteger(y)||y<2000||y>2100){status.textContent='Choose a valid financial year.';out.replaceChildren();return;}
  prefs.year=y;const selected=cs.filter(c=>!prefs.company||uid(c)===prefs.company);out.replaceChildren();status.textContent='Loading approved budget and ERP coverage…';
  const active=()=>status.isConnected&&epoch===token;
  if(prefs.company){
   const w=await rpc('project_budget_annual_workspace',{p_company:prefs.company,p_year:y}).catch(()=>null);if(!active())return;
   const ds=w?.departments||[];if(!ds.some(d=>String(d.id)===prefs.department))prefs.department='';
   dept.innerHTML=opt('','All authorized departments',prefs.department)+ds.map(d=>opt(d.id,d.name,prefs.department)).join('');dept.disabled=!ds.length;
  }else{prefs.department='';dept.innerHTML=opt('','Choose a company to filter departments','');dept.disabled=true;}
  const result=await Promise.all(selected.map(async c=>({c,r:await rpc('project_budget_annual_report',{p_company:uid(c),p_year:y,p_department:prefs.department?Number(prefs.department):null,p_project:null,p_approved_only:true}).catch(()=>null)})));if(!active())return;
  const rs=result.map(x=>x.r),ready=rs.filter(Boolean);status.textContent=!selected.length?'No authorized companies.':ready.length<selected.length?'Some company results are unavailable. Group totals are withheld.':'';
  const actualCash=x=>x==null?'—':cash(x);
  const perCompany=result.map(({c,r})=>{
   const coverage=(r?.coverage||[]).filter(x=>x.through&&String(x.month).startsWith(String(y)+'-'));
   const periods=new Set(coverage.map(x=>String(x.month).slice(0,7)));
   const latest=coverage.map(x=>x.through).sort().at(-1)||null;
   // Sum only covered monthly observations; annual totals can also contain old non-ERP records outside coverage.
   const months=(r?.monthly||[]).filter(x=>periods.has(String(x.month).slice(0,7))&&finite(x.actual));
   const amount=months.length===periods.size&&months.length?months.reduce((a,m)=>a+Number(m.actual),0):null;
   const classified=r?.reconciliation,unresolved=classified&&finite(classified.unclassified)&&finite(classified.unclassifiedRevenue)?
     'Cost ledger: '+cash(classified.unclassified)+' · Revenue: '+cash(classified.unclassifiedRevenue)+(Array.isArray(r.exceptions)?' · '+r.exceptions.reduce((n,e)=>n+(Number(e.count)||0),0)+' unresolved rows':''):null;
   const flags=[...(r?.warnings||[]),...(r?.exceptions||[])];
   return {c,r,coverage,periods,latest,amount,unresolved,hasNotes:flags.length>0};
  });
  const covered=perCompany.filter(x=>x.amount!==null);
  const actual=covered.length?covered.reduce((a,x)=>a+x.amount,0):null;
  const fullyCovered=covered.length===selected.length&&covered.every(x=>complete(x.r,y)&&x.r.totals?.actualComplete!==false);
  const cutoff=covered.map(x=>x.latest).filter(Boolean).sort().at(-1)||null;
  const tiles=[['Approved cost budget',sum(rs,'budgeted')],['Target cost',sum(rs,'target')],[fullyCovered?'ERP actual cost · closed year':'ERP actual cost · imported periods',actual],['Approved revenue budget',sum(rs,'revenueBudgeted')],['Direct sales · ERP ledger',sum(rs,'actualSalesRevenue')],['Project billing · invoice records',sum(rs,'actualProjectBilling')],['Legacy recorded income',sum(rs,'actualLegacyIncome')],['Overall actual profit',null]];
  out.innerHTML='<div class="grid enterprise-tiles">'+tiles.map(([k,v],i)=>'<div class="kpi"><span>'+k+'</span><strong>'+ (i===2?actualCash(v):cash(v))+'</strong></div>').join('')+'</div>'+monthlyChart(perCompany,y)+'<p id="enterprise-coverage" class="muted">'+(covered.length?'Actual includes '+covered.length+' of '+selected.length+' selected companies with '+covered.reduce((a,x)=>a+x.periods.size,0)+' covered company-months. Latest included import: '+esc(cutoff)+'. '+(fullyCovered?'All selected years closed.':'Partial coverage; each company may have a different cutoff.'):'No usable ERP actuals have been imported for this selection.')+'</p><p class="muted">Company totals use the report totals only; shared allocation detail is not added again. Available sales ledger, project billing and legacy income are distinct sources, not a recognized-revenue total. Overall actual profit is unavailable.</p><div class="table"><table><thead><tr><th>Company</th><th>Approved costs</th><th>Target</th><th>ERP costs in available periods</th><th>ERP source date</th><th>Covered months</th><th>Unresolved ledger classification</th></tr></thead><tbody>'+perCompany.map(({c,r,amount,latest,periods,unresolved,hasNotes})=>'<tr><th scope="row">'+esc(name(c))+'</th><td>'+cash(r?.totals?.budgeted)+'</td><td>'+cash(r?.totals?.target)+'</td><td>'+actualCash(amount)+'</td><td>'+esc(latest||'Not imported')+'</td><td>'+periods.size+' / 12</td><td>'+esc(unresolved||(hasNotes?'See report exceptions/coverage notes':'Not available for this scope'))+'</td></tr>').join('')+'</tbody></table></div>';

 }
 q('enterprise-year').onchange=load;q('enterprise-company').onchange=e=>{prefs.company=e.target.value;prefs.department='';load();};dept.onchange=e=>{prefs.department=e.target.value;load();};load();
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
function register(host,{rpc,companies,openPlan}){
 const cs=unique(companies);host.innerHTML='<h3>Company, department and sales plans</h3><div class="grid"><label class="field">Financial year<input id="combined-register-year" type="number" min="2000" max="2100" value="'+prefs.year+'"></label><label class="field">Company<select id="combined-register-company">'+opt('','All authorized companies',prefs.company)+cs.map(c=>opt(uid(c),name(c),prefs.company)).join('')+'</select></label></div><div id="combined-register-plans" role="status"></div>';
 const y=host.querySelector('input'),sel=host.querySelector('select'),out=host.querySelector('#combined-register-plans');let tick=0;
 async function load(){const t=++tick,year=Number(y.value);if(!Number.isInteger(year)||year<2000||year>2100){out.textContent='Choose a valid year.';return;}
  out.textContent='Loading authorized annual plans…';const data=await Promise.all(cs.filter(c=>!sel.value||sel.value===uid(c)).map(async c=>({c,w:await rpc('project_budget_annual_workspace',{p_company:uid(c),p_year:year}).catch(()=>null)})));if(!out.isConnected||tick!==t)return;
  const rows=data.flatMap(({c,w})=>[...(w?.plans||[]),...(w?.directSalesPlans||w?.salesPlans||[])].map(r=>({c,w,r})));
  const listed=[...new Map(rows.map(x=>[[uid(x.c),x.r.kind,x.r.id??x.r.reference??x.r.departmentId].join(':'),x])).values()];
  out.innerHTML=(data.some(x=>!x.w)?'<p>Some annual plans could not be loaded.</p>':'')+(listed.length?'<div class="table"><table><thead><tr><th>Company</th><th>Plan</th><th>Department or reference</th><th>Status</th><th></th></tr></thead><tbody>'+listed.map(({c,w,r},i)=>'<tr><td>'+esc(name(c))+'</td><td>'+esc(({company_overhead:'Company G&A',department_overhead:'Department G&A',sales_revenue:'Direct Sales Revenue',sales_cost:'Direct Sales Cost'})[r.kind]||r.kind||'Direct Sales')+'</td><td>'+esc(r.reference||r.salesReference||w.departments?.find(d=>String(d.id)===String(r.departmentId))?.name||'Company-wide')+'</td><td>'+esc(r.status||'—')+'</td><td><button type="button" data-plan-open="'+i+'">Open</button></td></tr>').join('')+'</tbody></table></div>':'<p>No annual plans found in this scope.</p>');
  out.querySelectorAll('[data-plan-open]').forEach(b=>b.onclick=()=>{const {c,r}=listed[Number(b.dataset.planOpen)];openPlan({company:uid(c),year,department:r.departmentId,tab:r.kind?.includes('sales')||r.salesReference?'sales':'overheads',planId:r.id});});
 }y.onchange=sel.onchange=load;load();
}
window.BudgetPortalNext={dashboard,actual,register,importAccess};
})();
