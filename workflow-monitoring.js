(()=>{'use strict';
const make=(tag,text,host)=>{const e=document.createElement(tag);if(text!==undefined&&text!==null)e.textContent=String(text);if(host)host.append(e);return e;};
const clockFormat=new Intl.DateTimeFormat('en-GB',{dateStyle:'medium',timeStyle:'short',timeZone:'Asia/Riyadh'});
const dayFormat=new Intl.DateTimeFormat('sv-SE',{year:'numeric',month:'2-digit',day:'2-digit',timeZone:'Asia/Riyadh'});
const label=x=>String(x??'').trim();
const openLinks=Object.freeze({'Supplier Pricing':'./supplier-pricing-status.html','Project Budgeting':'./project-budgeting.html','PRAS':'./payments-management.html'});
function build({root,rpc}){
 let generation=0,rows=[],offset=0,threshold=48,loaded=false;
 const head=make('div',null,root);head.className='monitor-head';
 const title=make('div',null,head);make('h2','Workflow Monitoring',title);make('p','Finance Manager · Read-only. Authorized companies and workspaces only.',title);
 const refresh=make('button','Refresh',head);refresh.type='button';
 const description=make('p','Shows work currently awaiting an action. Age is elapsed time, including weekends. The adjustable threshold is for follow-up only; it is not a company-wide SLA. A role-only owner means the system does not name an individual.',root);
 description.className='monitor-description';
 const info=make('p','',root);info.setAttribute('role','status');info.className='monitor-status';
 const metrics=make('div',null,root);metrics.className='monitor-kpis';
 const filters=make('div',null,root);filters.className='monitor-filters';
 function selectField(name){const l=make('label',name,filters),s=make('select',null,l);s.setAttribute('aria-label',name);return s;}
 const portal=selectField('Portal'),company=selectField('Company'),stage=selectField('Current stage'),owner=selectField('Waiting with');
 const l=make('label','Search reference or employee',filters),search=make('input',null,l);search.type='search';search.placeholder='Search';search.setAttribute('aria-label','Search reference or employee');
 const t=make('label','Age threshold (hours)',filters),hours=make('input',null,t);hours.type='number';hours.min='1';hours.max='720';hours.value=String(threshold);hours.setAttribute('aria-label','Age threshold in hours');
 const o=make('label',null,filters),only=make('input',null,o);only.type='checkbox';o.append(document.createTextNode(' Overdue only'));
 const tableHost=make('div',null,root);tableHost.className='monitor-table-wrap';
 const pager=make('div',null,root);pager.className='actions';const prev=make('button','Previous',pager),next=make('button','Next',pager),count=make('span','',pager);prev.type=next.type='button';
 const dateAge=row=>{const ts=Date.parse(row.waiting_since||'');return Number.isFinite(ts)&&ts<=Date.now()?Math.max(0,(Date.now()-ts)/3600000):null;};
 const due=row=>typeof row.due_date==='string'&&/^\d{4}-\d{2}-\d{2}$/.test(row.due_date)&&row.due_date<dayFormat.format(new Date());
 const late=row=>due(row)|| (dateAge(row)!==null&&dateAge(row)>=threshold);
 const roleOnly=row=>!label(row.owner)||/(\(role(?: queue)?\)|unassigned|role only|role not recorded|multiple assigned)/i.test(label(row.owner));
 const ageLabel=row=>{const age=dateAge(row);if(age===null)return 'Unknown';if(age<1)return Math.floor(age*60)+' min';if(age<24)return Math.floor(age)+' h';return Math.floor(age/24)+' d '+Math.floor(age%24)+' h';};
 const showDate=x=>{if(!x)return '—';const ts=new Date(x);return Number.isNaN(+ts)?'—':clockFormat.format(ts);};
 function options(el,field){const previous=el.value;const distinct=[...new Set(rows.map(x=>label(x[field])).filter(Boolean))].sort((a,b)=>a.localeCompare(b));el.replaceChildren(new Option('All',''),...distinct.map(v=>new Option(v,v)));el.value=distinct.includes(previous)?previous:'';}
 function kpi(name,value,danger=false){const card=make('div',null,metrics);card.className='monitor-kpi'+(danger?' monitor-alert':'');make('span',name,card);make('strong',value,card);}
 function render(){if(!loaded)return;
  threshold=Math.min(720,Math.max(1,Number(hours.value)||48));
  const q=search.value.toLowerCase().trim();
  const filtered=rows.filter(x=>(!portal.value||label(x.portal)===portal.value)&&(!company.value||label(x.company)===company.value)&&(!stage.value||label(x.stage)===stage.value)&&(!owner.value||label(x.owner)===owner.value)&&(!q||[x.reference,x.work_type,x.department,x.stage,x.owner,x.company].some(v=>label(v).toLowerCase().includes(q))));
  metrics.replaceChildren();kpi('Open work items',filtered.length);kpi('Overdue / past due date',filtered.filter(late).length,true);kpi('No named owner',filtered.filter(roleOnly).length);kpi('Age unknown',filtered.filter(x=>dateAge(x)===null).length);
  const visible=filtered.filter(x=>!only.checked||late(x)).sort((a,b)=>Number(late(b))-Number(late(a))||(dateAge(b)??-1)-(dateAge(a)??-1)||label(a.reference).localeCompare(label(b.reference)));
  offset=Math.min(offset,Math.max(0,Math.floor((visible.length-1)/50)*50));
  tableHost.replaceChildren();
  if(!visible.length){make('p',rows.length?'No matching work items.':'No open work items in your authorized scope.',tableHost);}
  else{
   const table=make('table',null,tableHost);table.className='monitor-table';const th=table.createTHead().insertRow(),tb=table.createTBody();
   for(const name of ['Portal','Company','Department','Reference','Work type','Stage','Waiting with','Waiting since (AST)','Age','Due date','Status','Portal']){const e=make('th',name,th);e.scope='col';}
   for(const row of visible.slice(offset,offset+50)){const tr=tb.insertRow();for(const value of [row.portal,row.company,row.department,row.reference,row.work_type,row.stage,row.owner||'Unassigned',showDate(row.waiting_since),ageLabel(row),row.due_date||'—',due(row)?'Past due date':late(row)?'Over threshold':dateAge(row)===null?'Age unavailable':'Waiting'])make('td',label(value)||'—',tr);if(late(row))tr.className='monitor-row-alert';const action=make('td',null,tr);if(openLinks[row.portal]){const a=make('a','Open portal',action);a.href=openLinks[row.portal];}else action.textContent='—';}
  }
  prev.disabled=offset===0;next.disabled=offset+50>=visible.length;count.textContent=visible.length?(offset+1)+'–'+Math.min(offset+50,visible.length)+' of '+visible.length:'0 results';
 }
 for(const el of [portal,company,stage,owner,only,hours])el.onchange=()=>{offset=0;render();};
 search.oninput=()=>{offset=0;render();};prev.onclick=()=>{offset-=50;render();};next.onclick=()=>{offset+=50;render();};
 async function load(){
  const id=++generation;refresh.disabled=true;info.textContent='Loading authorized workflow…';
  try{
   const payload=await rpc('workflow_monitoring',{});
   if(id!==generation||root.hidden)return;
   const data=Array.isArray(payload)?payload:payload?.rows;
   if(!Array.isArray(data))throw Error('Workflow results unavailable.');
   rows=data;loaded=true;offset=0;
   for(const [e,k] of [[portal,'portal'],[company,'company'],[stage,'stage'],[owner,'owner']])options(e,k);
   render();const cover=Array.isArray(payload?.coverage)?payload.coverage.map(label).join(', '):'';
   const unavailable=Array.isArray(payload?.unavailable)?payload.unavailable.map(label).join(', '):'';
   info.textContent='Last checked: '+clockFormat.format(new Date())+(cover?' · Reporting scope: '+cover:'')+(unavailable?' · Not available: '+unavailable:'');
  }catch(error){if(id===generation){loaded=false;rows=[];metrics.replaceChildren();tableHost.replaceChildren();count.textContent='';info.textContent='Could not load workflow monitoring. '+(error.message||'Use Refresh to try again.');}}
  finally{if(id===generation)refresh.disabled=false;}
 }
 refresh.onclick=load;
 function resetFilters(){for(const select of [portal,company,stage,owner])select.replaceChildren(new Option('All',''));search.value='';only.checked=false;threshold=48;hours.value='48';}
 return {open(){resetFilters();rows=[];loaded=false;offset=0;metrics.replaceChildren();tableHost.replaceChildren();count.textContent='';root.hidden=false;return load();},close(){++generation;root.hidden=true;rows=[];loaded=false;resetFilters();metrics.replaceChildren();tableHost.replaceChildren();info.textContent='';count.textContent='';refresh.disabled=false;}};
}
function badges({hub,rpc}){
 const targets={pras:'pras-module',pricing:'pricing-module',budget:'project-budgeting-live-module'};
 const nodes={};let enabled=false,timer=null,generation=0,busyGeneration=null;
 for(const [portal,id] of Object.entries(targets)){const card=document.getElementById(id);if(!card)continue;const badge=make('span','',card);badge.className='workspace-pending-badge';badge.hidden=true;badge.setAttribute('aria-live','polite');nodes[portal]=badge;}
 function clear(){for(const b of Object.values(nodes)){b.hidden=true;b.classList.remove('workspace-pending-unknown');b.textContent='';b.removeAttribute('aria-label');b.removeAttribute('title');}}
 async function refresh(){if(!enabled||document.hidden||hub.hidden||busyGeneration!==null)return;const id=++generation;busyGeneration=id;try{const data=await rpc('my_workflow_pending_counts',{});if(id!==generation||!enabled)return;for(const [k,b] of Object.entries(nodes)){const n=data?.[k];if(typeof n!=='number'||!Number.isInteger(n)||n<0){b.hidden=b.parentElement.hidden;b.textContent='?';b.classList.add('workspace-pending-unknown');b.title='Pending count unavailable; open workspace to check';b.setAttribute('aria-label',b.title);continue;}b.classList.remove('workspace-pending-unknown');if(n===0){b.hidden=true;b.textContent='';b.removeAttribute('title');b.removeAttribute('aria-label');continue;}b.textContent=n>99?'99+':String(n);b.title=n+' work items awaiting your action';b.setAttribute('aria-label',b.title);b.hidden=false;}}catch{if(id===generation){for(const b of Object.values(nodes)){b.hidden=b.parentElement.hidden;b.textContent='?';b.classList.add('workspace-pending-unknown');b.title='Pending count unavailable; open workspace to check';b.setAttribute('aria-label',b.title);}}}finally{if(busyGeneration===id)busyGeneration=null;}}
 document.addEventListener('visibilitychange',()=>{if(!document.hidden)void refresh();});window.addEventListener('pageshow',()=>void refresh());
 return {start(){enabled=true;clear();if(timer)clearInterval(timer);timer=setInterval(refresh,45000);void refresh();},stop(){enabled=false;++generation;busyGeneration=null;if(timer)clearInterval(timer);timer=null;clear();},refresh};
}
window.WorkspaceWorkflowMonitor={build,badges};
})();