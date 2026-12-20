const assert=require('node:assert/strict'),crypto=require('node:crypto'),fs=require('node:fs'),path=require('node:path'),vm=require('node:vm');
const root=path.resolve(__dirname,'..'),read=name=>fs.readFileSync(path.join(root,name),'utf8');
const tick=()=>new Promise(r=>setImmediate(r));
const deferred=()=>{let resolve,reject;const promise=new Promise((a,b)=>{resolve=a;reject=b});return {promise,resolve,reject};};
(async()=>{
 // Enforce actual browser policy hashes, not only JS syntax in JSDOM.
 for(const file of fs.readdirSync(root).filter(x=>x.endsWith('.html'))){
  const html=read(file),meta=html.match(/<meta[^>]*http-equiv=["']Content-Security-Policy["'][^>]*>/i)?.[0];
  if(!meta?.includes('sha256-'))continue;
  const scriptSrc=meta.match(/script-src ([^;]+)/)?.[1]||'';
  assert(!scriptSrc.includes("'unsafe-inline'"),file+' must not bypass strict CSP');
  for(const m of html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)){
   if(!m[2].trim()||/\bsrc\s*=/i.test(m[1]))continue;
   const hash=crypto.createHash('sha256').update(m[2]).digest('base64');
   assert(scriptSrc.includes("'sha256-"+hash+"'"),file+' CSP hash does not match exact inline script');
  }
 }
 const bud=read('project-budgeting.html'),entry=bud.slice(bud.indexOf('async function bootLive(){'),bud.indexOf('function liveStatus(o)'));
 const reg=deferred(),cat=deferred(),seen=[],node={hidden:false,innerHTML:''};
 const c=vm.createContext({liveRpc:(name)=>{seen.push(name);return name==='budget_v2_access'?Promise.resolve({system_admin:false}):cat.promise},fetchBudgets:()=>{seen.push('budgets');return reg.promise},location:{replace:()=>seen.push('admin')},E:()=>node,esc:String,
  saved:[],liveCatalog:null,liveReady:false,work:null,structuredClone, fresh:()=>({id:null}),render:()=>seen.push('render')});
 vm.runInContext(entry,c);const boot=vm.runInContext('bootLive()',c);await tick();
 assert.deepEqual(seen,['budget_v2_access','project_budget_catalog','budgets']);
 cat.resolve({access:{can_view:true}});await tick();assert(!c.liveReady);
 reg.resolve([]);await boot;assert(c.liveReady);assert.equal(seen.at(-1),'render');
 seen.length=0;c.liveRpc=async name=>{seen.push(name);return {system_admin:true};};await vm.runInContext('bootLive()',c);assert.deepEqual(seen,['budget_v2_access','admin']);
 // Verify the hub starts independently authorized discovery calls in a single batch.
 const hub=read('index.html'),start=hub.indexOf('async function openSession(){'),end=hub.indexOf('function showWorkspaceHub()',start);
 const waiting=[],calls=[],elements=new Map();const el=id=>elements.has(id)?elements.get(id):(elements.set(id,{}),elements.get(id));
 const h=vm.createContext({session:{expires:Date.now()+50000},openWorkspaceLogin:async()=>true,resetMonitorControls:()=>{},refreshSession:async()=>{},
  rpc:(name)=>{calls.push(name);if(name==='access')return Promise.resolve({system_admin:false,can_view:false});let d=deferred();waiting.push([name,d]);return d.promise;},
  request:()=>{calls.push('project_budget_catalog');let d=deferred();waiting.push(['project_budget_catalog',d]);return d.promise;},
  currentWorkspaceEntries:[],currentScopedSharedData:false,currentAccess:null,currentPricingAccess:null,currentPricingDestination:null,currentSharedHistory:false,currentMonitorAccess:false,
  byId:el,hasAssignedWorkspace:()=>false,supplierPricingHomeDestination:()=> './supplier-workflow.html?stage=finance',assignedWorkspaceUrl:()=>'',login:{},status:{},monitorControls:()=>{},pendingBadgeInstance:{start:()=>{}},
  URL,location:{href:'https://local.test/'},history:{replaceState:()=>{}}});el('workspace').dataset={};
 vm.runInContext(hub.slice(start,end),h);const opened=vm.runInContext('openSession()',h);await tick();
 assert.equal(waiting.length,9);assert.equal(calls[0],'access');
 for(const [name,d] of waiting)d.resolve(name==='pricing_access'?{can_enter:true}:name==='my_pricing_assignments'?[]:name==='project_budget_catalog'?{access:{can_view:true}}:true);
 await opened;assert.equal(el('pricing-module').hidden,false);assert.equal(el('project-budgeting-live-module').hidden,false);
 // Actual PRAS startup function: all three independent reads begin before bootstrap
 // finishes, data cannot be painted before the verified workspace is ready.
 const pras=read('payments-management.js'),a=pras.indexOf('  async function loadWorkspace('),b=pras.indexOf('  const bankRetry=',a);
 const queueC=[],pending=new Map(),dummy={hidden:false,dataset:{}};
 const g=vm.createContext({generation:1,workspaceRequest:0,adminFrame:false,archivedDrafts:false,creatorView:'draft',rpc:(name)=>{queueC.push(name);const d=deferred();pending.set(name,d);return d.promise;},location:{replace:()=>{}},operations:{hidden:true},data:null,page:0,window:{},renderDrafts:()=>{queueC.push('paint')},$:()=>dummy,
  functionalAccess:{configure:()=>{}},nativeOrganization:{configure:()=>{}},filingAdmin:{configure:()=>{}},fiscal:{reset:()=>{}},sessionAudit:{configure:()=>{}},fxPolicy:{configure:()=>{}},approverLimit:{configure:()=>{}},finalBank:{refresh:()=>{}},handoff:{loadCreator:()=>{}},notifications:{start:()=>queueC.push('notifications')}});
 vm.runInContext(pras.slice(a,b),g);const load=vm.runInContext('loadWorkspace(0)',g);await tick();
 assert.deepEqual(queueC,['native_filing_origins','native_bank_workspace','native_bootstrap']);
 pending.get('native_filing_origins').resolve([]);pending.get('native_bank_workspace').resolve([]);await tick();assert(!queueC.includes('paint'));
 pending.get('native_bootstrap').resolve({state:'ready',administrator:false});assert.equal(await load,'ready');assert(queueC.includes('paint')&&queueC.includes('notifications'));
 const ba=pras.indexOf('  const bankRetry='),bb=pras.indexOf('  function clearWorkspace()',ba);
 const bankCalls=[], bankDefaults=deferred(), adjustment=deferred(), bankStatus={hidden:true,textContent:''},retrial={};
 const bankCtx=vm.createContext({adminFrame:false,generation:1,$:()=>retrial,status:bankStatus,
  masterData:{configureTreasury:()=>{bankCalls.push('definitions');return bankDefaults.promise}},
  centralOpening:{open:async()=>{bankCalls.push('opening');return true}},balanceAdjustments:{open:()=>{bankCalls.push('adjustments');return adjustment.promise}},
  cashFunding:{open:async()=>{bankCalls.push('funding');return [{can_finance:true}]}},fiscal:{configure:()=>bankCalls.push('fiscal')},
  interbank:{open:()=>bankCalls.push('interbank'),reset:()=>{}},bankCollections:{open:()=>bankCalls.push('collections')},setTimeout});
 vm.runInContext(pras.slice(ba,bb),bankCtx);const banking=vm.runInContext('loadBankSections()',bankCtx);await tick();
 assert.deepEqual(bankCalls,['definitions','adjustments']);
 adjustment.resolve(true);await tick();assert(bankCalls.includes('funding')&&bankCalls.includes('collections'));assert(!bankCalls.includes('opening'));
 bankDefaults.resolve(true);await banking;assert(bankCalls.includes('opening'));assert.equal(retrial.hidden,true);
 console.log('PASS: exact strict CSP hashes, Budget correct endpoint, parallel Home discovery and PRAS reads, authorization before paint and two bank-load lanes');
})().catch(e=>{console.error(e.message);process.exit(1)});
