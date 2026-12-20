const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path'),vm=require('node:vm');
const {JSDOM}=require('jsdom');
const root=path.resolve(__dirname,'..'),read=f=>fs.readFileSync(path.join(root,f),'utf8');
(async()=>{
 const hub=read('index.html'), html=read('supplier-pricing.html'), workflow=read('supplier-workflow.html');
 const dom=new JSDOM(hub);const document=dom.window.document;
 assert.equal(document.querySelectorAll('#module-hub #pricing-module').length,1);
 assert.equal(document.querySelector('#pricing-issuer-module'),null);
 assert.equal(document.querySelector('#project-manager-module'),null);
 const ctx=vm.createContext({});
 vm.runInContext(hub.slice(hub.indexOf('function supplierPricingHomeDestination('),hub.indexOf('async function openSession(){')),ctx);
 const route=ctx.supplierPricingHomeDestination;
 const master={scoped_assignment:true,can_enter:true,scoped_review:true,scoped_technical:true,scoped_issue:true,permissions:{can_enter:true,can_add:true,can_edit:true,can_submit:true}};
 assert.match(route(master,true,true,true),/supplier-pricing\.html/);
 assert.equal(route({scoped_assignment:true,scoped_issue:true,permissions:{}},true,false,true),'./supplier-workflow.html?stage=issue');
 assert.equal(route({scoped_assignment:true,scoped_technical:true,permissions:{}},true,true,false),'./supplier-workflow.html?stage=project');
 assert.equal(route({scoped_assignment:true,scoped_finance:true,permissions:{}},true,false,false),'./supplier-workflow.html?stage=finance');
 assert.equal(route({scoped_assignment:true,scoped_review:true,permissions:{}},true,false,false),'./supplier-workflow.html?stage=purchasing');
 assert.equal(route({},false,false,true),'./supplier-workflow.html?stage=issue');
 assert.equal(route({},false,true,false),'./supplier-workflow.html?stage=project');
 assert.equal(route({},true,false,false),'assigned');assert.equal(route({},false,false,false),null);
 dom.window.close();
 const navDom=new JSDOM('<nav id="pricing-workflow-navigation"></nav>',{runScripts:'outside-only'});const w=navDom.window;
 w.eval(read('supplier-pricing-navigation.js'));const n=w.SupplierPricingNavigation.mount(w.document.querySelector('nav'),()=>false);
 n.update({canRead:false,canCreate:true,canManageStages:false,allowedStages:['creator','project','purchasing','issue']});
 const link=t=>[...w.document.querySelectorAll('a')].find(a=>a.textContent===t);
 assert.equal(link('My Comparisons').hidden,false);assert.equal(link('Vendor Purchase Order Issuance').hidden,false);
 assert.equal(link('Financial Manager').hidden,true);assert.equal(link('Supplier Purchase Volume').hidden,true);
 n.update({canRead:false,canCreate:false,canManageStages:false,allowedStages:['issue']});
 assert.equal(link('My Comparisons').hidden,true);assert.equal(link('Vendor Purchase Order Issuance').hidden,false);
 navDom.window.close();
 const stages=['creator','project','purchasing','issue'], elements=new Map(), calls=[];
 const q=s=>elements.has(s)?elements.get(s):(elements.set(s,{hidden:true,disabled:false}),elements.get(s));
 const init=html.slice(html.indexOf('async function initializePricing(){'),html.indexOf('initializePricing().catch'));
 const access={...master,permissions:{...master.permissions,can_read:false,can_review:true}};
 let navState;
 const test=vm.createContext({q,document:{querySelectorAll:()=>[],addEventListener:()=>{}},window:{addEventListener:()=>{},setInterval:()=>{}},
  URL,URLSearchParams,location:{href:'https://test.example/supplier-pricing.html',search:'',replace:x=>calls.push(x)},history:{replaceState:()=>{}},
  rpc:async(name)=>name==='access'?{system_admin:false}:name==='pricing_access'?access:name==='pricing_line_inbox_stages'?stages:false,
  pricingAccess:null,financeDeleteAccess:false,financeCreatorAccess:false,refreshPricingQuoteCleanupButton:()=>{},refreshFinanceCreatorOptions:()=>{},
  workflowNav:{update:x=>navState=x},showPricingView:()=>calls.push('legacy queue'),restorePricingView:()=>calls.push('creator home'),
  refreshReviewQueue:async()=>{},refreshVisiblePricingQueues:()=>{},loadPricingMaster:async()=>calls.push('catalog'),
  loadDemoPracticeIds:async()=>{},loadMyComparisons:async()=>calls.push('own comparisons'),visiblePricingView:'comparisons',tenderBaseline:false,
  message:()=>{},loadMembers:async()=>{},loadFinalQueue:async()=>{}});
 vm.runInContext(init,test);await vm.runInContext('initializePricing()',test);
 assert(calls.includes('catalog')&&calls.includes('own comparisons')&&calls.includes('creator home'));assert(!calls.includes('legacy queue'));
 assert.equal(q('#po-issuance-shortcut').hidden,false);assert.equal(navState.canRead,false);assert.equal(navState.canCreate,true);
 assert(workflow.includes("canCreate:roles.includes('creator')"));
 for(const content of [hub,html,workflow])for(const part of content.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/g))if(part[1].trim())new vm.Script(part[1]);
 console.log('PASS: single Supplier Pricing portal, role-only routes, Master issue tab inside Pricing, scoped creator catalog/own list, no report expansion');
})().catch(e=>{console.error(e);process.exit(1)});
