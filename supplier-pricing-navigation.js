(() => {
 const stages = [
  ['project', 'Project Manager Review'],
  ['purchasing', 'Purchasing Manager Review'],
  ['finance', 'Financial Manager'],
  ['issue', 'Vendor Purchase Order Issuance']
 ];
 const reports = [
  ['open-status', 'Open Comparison Status'],
  ['completed-comparisons', 'Completed Comparisons'],
  ['po-materials', 'Materials by Client Purchase Request'],
  ['history', 'Approved Item and Supplier History'],
  ['supplier-volume', 'Supplier Purchase Volume'],
  ['report', 'Current Comparison Report'],
  ['completed', 'Completed Workflow Movements']
 ];
 function mount(nav, onNavigate) {
  const element = (tag, label) => {
   const el = document.createElement(tag);
   if (label) el.textContent = label;
   return el;
  };
  const row = element('div');
  row.className = 'pricing-workflow-row';
  const reportButton = element('button', 'Reports');
  reportButton.type = 'button';
  reportButton.className = 'pricing-workflow-tab';
  reportButton.setAttribute('aria-expanded', 'false');
  reportButton.setAttribute('aria-controls', 'pricing-report-options');
  const menu = element('div');
  menu.id = 'pricing-report-options';
  menu.className = 'pricing-report-options';
  menu.hidden = true;
  const reportOpen = (open, focus = false) => {
   menu.hidden = !open;
   reportButton.setAttribute('aria-expanded', String(open));
   if (open && focus) menu.querySelector('a:not([hidden])')?.focus();
  };
  const pricingUrl = view => './supplier-pricing.html?view=' + view;
  const makeLink = (label, href, key) => {
   const link = element('a', label);
   link.href = href;
   link.onclick = event => {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    reportOpen(false);
    if (onNavigate?.(key)) event.preventDefault();
   };
   return link;
  };
  const comparisons = makeLink('My Comparisons', pricingUrl('comparisons'), 'comparisons');
  comparisons.className = 'pricing-workflow-tab';
  row.append(comparisons);
  const registryButton=element('button','Vendor Registry');registryButton.type='button';registryButton.className='pricing-workflow-tab';registryButton.hidden=true;
  const reviewButton=element('button','Vendor registration reviews');reviewButton.type='button';reviewButton.className='pricing-workflow-tab';reviewButton.hidden=true;
  let registryAction=null,registryAllowed=false,reviewAllowed=false,currentView='';
  const refreshVendorActions=()=>{registryButton.hidden=!registryAction||!registryAllowed;reviewButton.hidden=!registryAction||!reviewAllowed||!['purchasing','review-queue'].includes(currentView);};
  reviewButton.onclick=()=>{reportOpen(false);registryAction?.({reviewOnly:true});};
  registryButton.onclick=()=>{reportOpen(false);registryAction?.({});};
  row.append(registryButton);
  const stageLinks = new Map(stages.map(([stage, label]) => {
   const link = makeLink(label, './supplier-workflow.html?stage=' + stage, stage);
   link.className = 'pricing-workflow-tab';
   row.append(link);
   return [stage, link];
  }));
  const reportLinks = new Map(reports.map(([view, label]) => {
   const link = makeLink(label, view==='open-status'?'./supplier-pricing-status.html':view==='supplier-volume'?'./supplier-pricing-history.html?view=supplier-volume':view==='completed'?'./supplier-workflow.html?stage=completed':pricingUrl(view), view);
   menu.append(link);
   return [view, link];
  }));
  row.append(reviewButton,reportButton);
  nav.replaceChildren(row, menu);
  reportButton.onclick = event => reportOpen(menu.hidden, event.detail === 0);
  nav.addEventListener('keydown', event => {
   if (event.key !== 'Escape' || menu.hidden) return;
   reportOpen(false);
   reportButton.focus();
  });
  document.addEventListener('click', event => {
   if (!nav.contains(event.target)) reportOpen(false);
  });
  nav.addEventListener('focusout', event => {
   if (!nav.contains(event.relatedTarget)) reportOpen(false);
  });
  return {
   update({ canRead, canCreate = false, canRegisterVendor = canCreate, canManageStages, canOverseeWorkflow = false, allowedStages }) {
    comparisons.textContent = canOverseeWorkflow ? 'All Comparisons' : 'My Comparisons';
    comparisons.hidden = !(canRead||canCreate);
    registryAllowed=canRegisterVendor||allowedStages.includes('finance');reviewAllowed=allowedStages.includes('purchasing');refreshVendorActions();
    const canTrack=canRead||canOverseeWorkflow||allowedStages.length>0;
    reportButton.hidden = !canTrack;
    for(const [view,link] of reportLinks)link.hidden=view==='open-status'?!canTrack:!canRead;
    reportLinks.get('report').hidden = true;
    reportLinks.get('completed').hidden = !canOverseeWorkflow;
    for (const [stage, link] of stageLinks) {
     link.hidden = !allowedStages.includes(stage);
    }
    nav.hidden = !canRead && !canCreate && !canManageStages && !allowedStages.length;
   },
   setRegistryAction(action) {
    registryAction=action;refreshVendorActions();
   },
   setReportAvailable(available) {
    reportLinks.get('report').hidden = !available;
   },
   setCurrent(view) {
    currentView=view;refreshVendorActions();
    for (const [key, link] of [['comparisons', comparisons], ...stageLinks, ...reportLinks]) {
     if (view === key) link.setAttribute('aria-current', 'page');
     else link.removeAttribute('aria-current');
    }
    reportButton.classList.toggle('is-current', reportLinks.has(view));
   }
  };
 }
 globalThis.SupplierPricingNavigation = { mount, stages };
})();
