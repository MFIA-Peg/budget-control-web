(function(root){
 'use strict';
 const portalLabels={pras:'PRAS',budget:'Project Budgeting',pricing:'Supplier Pricing'};
 const roleLabels={
  pras:{creator:'Initiator',manager:'Department Manager',project:'Project Manager',finance:'Finance Manager',final:'Final Approver',bank:'Bank Officer',cash:'Cash Custodian',treasury:'Treasury Reviewer',accounting:'Accountant',report:'Reports'},
  budget:{controller:'Budget Controller',entry:'Initiator',reviewer:'Department Manager (View only)',procurement_manager:'Legacy Procurement Role',approver:'Finance Manager',actuals:'Actual Cost Entry',report:'Reports'},
  pricing:{entry:'Procurement Officer',reviewer:'Department Manager',project_manager:'Project Manager',approver:'Finance Manager',issuer:'Vendor PO Issuer',report:'Reports'}
 };
 const common={manage_company:'Prepare and monitor all company budgets (no approval)',request_comparison:'Request Comparison',department_comparison:'Department Comparison',customer_comparison:'Customer Comparison',project_comparison:'Project Comparison',company_comparison:'Company Comparison',add:'Add',edit:'Edit',delete:'Delete',submit:'Send for review',issue:'Issue Vendor PO',read:'View Reports',export:'Export Reports',review:'Review',review_second:'Second review',technical_review:'Technical review',return:'Return',approve:'Approve',upload:'Upload bank transfers',proof:'Attach proof',post:'Post accounting entry',enter:'Enter actual costs'};
 function title(code){return String(code||'').replaceAll('_',' ').replace(/^./,c=>c.toUpperCase());}
 function permission(portal,role,code){
  if(code==='add'&&portal==='pricing')return 'Create comparison';
  if(code==='add'&&portal==='budget')return 'Create budget';
  if(portal==='budget'&&role==='reviewer'&&code==='review')return 'View department budgets';
  if(portal==='budget'&&role==='entry'&&code==='submit')return 'Submit to Finance';
  if(code==='add'&&portal==='pras'&&role==='creator')return 'Create payment request';
  return common[code]||title(code);
 }
 function summarize(user,summary,org){
  if(user.system_admin)return {roles:['System Administrator'],rows:[{department:'—',lines:['System Administration']}]};
  if(!user.active)return {roles:['Suspended'],rows:[{department:'—',lines:['No active access']}]};
  if(!summary||!Array.isArray(summary.permissions)||summary.user_id!==user.user_id)
   return {roles:['Permissions unavailable'],rows:[{department:'—',lines:['Permissions unavailable']}]};
  const groups=new Map(), roleGroups=new Map();
  const home=org?.home, companies=org?.choices||[];
  function group(c,d,company,department){
   const key=String(c)+'/'+String(d);
   if(!groups.has(key))groups.set(key,{company:company||'Unknown company',department:department||'Assigned department',portals:new Map(),key});
   const result=groups.get(key);
   if(company)result.company=company;if(department)result.department=department;
   return result;
  }
  if(home){
   const company=companies.find(c=>c.id===home.company_id),dep=company?.departments?.find(d=>String(d.id)===String(home.department_id));
   group(home.company_id,home.department_id,company?.name,dep?.name);
  }
  for(const leaf of summary.permissions){
   if(!portalLabels[leaf.portal])continue;
   if(leaf.portal==='budget'&&(leaf.role_code==='procurement_manager'||(leaf.role_code==='reviewer'&&leaf.permission_code!=='review')||leaf.role_code==='actuals'))continue;
   const portal=leaf.portal,role=leaf.role_code, label=roleLabels[portal]?.[role]||title(role);
   const target=group(leaf.company_id,leaf.department_id,leaf.company,leaf.department);
   if(!target.portals.has(portal))target.portals.set(portal,new Map());
   const roles=target.portals.get(portal);
   if(!roles.has(label))roles.set(label,new Set());
   roles.get(label).add(permission(portal,role,leaf.permission_code));
   if(!roleGroups.has(portal))roleGroups.set(portal,new Set());
   roleGroups.get(portal).add(label);
  }
  const roles=[];
  if(summary.pras_master)roles.push('PRAS Master');
  if(summary.operational_master)roles.push('Operational Master');
  for(const [portal,labels] of roleGroups){
   const visible=[...labels].filter(s=>s!=='Reports'||labels.size===1);
   roles.push(portalLabels[portal]+': '+visible.join(', '));
  }
  const showCompany=companies.length>1||new Set([...groups.values()].map(g=>g.company)).size>1;
  const rows=[...groups.values()].map(g=>({department:(showCompany?g.company+' / ':'')+g.department,
   lines:g.portals.size?[...g.portals].map(([portal,r])=>portalLabels[portal]+': '+[...r].map(([label,p])=>label+' ('+[...p].join(', ')+')').join('; ')):['No active permissions']}));
  return {roles:roles.length?roles:['No access'],rows:rows.length?rows:[{department:'—',lines:['No access']}]};
 }
 root.UserPermissionSummary={summarize};
})(typeof window==='object'?window:globalThis);
