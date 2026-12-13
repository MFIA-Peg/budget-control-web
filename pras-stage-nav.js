(() => {
  const get = id => document.getElementById(id);
  const root = get('pras-stages');
  const operations = get('pras-operations');
  const nav = get('pras-stage-nav');
  const secondary = get('pras-section-nav');
  const heading = get('pras-stage-heading');
  const review = get('beneficiary-review');
  const finance = get('payment-finance-queue');
  const treasury = get('treasury-panel');
  const master = get('pras-master-data');
  const frame = get('pras-users-frame');
  const pane = (key,label,...ids) => ({key,label,ids});
  const stage = (key,label,...sections) => ({key,label,sections});
  const stages = [
    stage('system','System Administration',
      pane('companies','Companies','pras-master-data'),
      pane('departments','Departments','pras-master-data'),
      pane('projects','Projects','pras-master-data'),
      pane('users','Users','pras-user-setup'),
      pane('assignments','User Assignments','pras-functional-configuration'),
      pane('roles','Functional Roles','pras-functional-configuration'),
      pane('banks','Bank Accounts','pras-master-data'),
      pane('cash_boxes','Cash Boxes','pras-master-data'),
      pane('treasury_limits','Treasury Account Limits','pras-treasury-settings'),
      pane('access','Access and Roles','requester-access','review-settings','master-review-backup-mount'),
      pane('audit','Session Audit','pras-session-audit'),
      pane('budgets','Budgets and Periods','payment-budget','fiscal-periods','pras-master-data','project-cost-centers'),
      pane('policy','Approval Settings','payment-approval-policy','approver-limits','fx-payment-policy')),
    stage('accounts','Banks & Cash Boxes',
      pane('register','Bank and Cash Accounts','treasury-account-area'),
      pane('transfers','Treasury Transfers','internal-transfers'),
      pane('rates','Exchange Rates','fx-rate-panel')),
    stage('beneficiaries','Beneficiaries',
      pane('register','Beneficiary Register','beneficiary-registry'),
      pane('review','Beneficiary Review','beneficiary-review-area'),
      pane('banks','Beneficiary Bank Accounts','bank-queue'),
      pane('holds','Payment Holds','beneficiary-payment-holds')),
    stage('requests','Payment Requests',
      pane('drafts','Payment Requests','pras-requester-panel'),
      pane('register','Beneficiary Register','beneficiary-registry'),
      pane('notifications','Notifications','payment-notifications'),
      pane('backup','Act on Behalf','payment-backup-panel')),
    stage('initial','Initial Approval',pane('queue','Finance Review','payment-finance-queue')),
    stage('final','Final Approval',pane('queue','Executive Review','payment-finance-queue')),
    stage('handoff','Treasury Submission',
      pane('allocation','Allocate Funds','treasury-payment-section'),
      pane('confirmation','Bank Upload and Cash Confirmation','treasury-handoff-panel')),
    stage('bank','Bank Authorization',pane('queue','Authorizations','bank-authorization-panel')),
    stage('proof','Payment Proof',
      pane('records','Payment Proof','execution-panel','accounting-proof-panel'),
      pane('notifications','Notifications','payment-notifications')),
    stage('reports','Reports',
      pane('payments','Payment Reports','payment-reports'),
      pane('accounts','Account Statements and Reconciliation','treasury-account-area'))
  ];
  const panels = [...new Set(stages.flatMap(item=>item.sections.flatMap(section=>section.ids)))].map(get);
  const [initial,initialSection] = location.hash.slice(1).split('/');
  const previousLimitsLink = initial==='accounts' && initialSection==='limits';
  let active = initial==='company' || previousLimitsLink ? 'system' : initial;
  let selected = previousLimitsLink ? 'treasury_limits' : initial==='company' ? 'companies' : initialSection;
  if (initial==='system' && initialSection==='units') selected = 'departments';
  if (initial==='system' && initialSection==='centers') selected = 'budgets';
  let previousMaster;
  let previousFunctional;

  function available(panel,item) {
    if (panel.hidden || (operations.hidden && operations.contains(panel))
      || (review.hidden && review.contains(panel)) || (treasury.hidden && treasury.contains(panel))) return false;
    if (panel.id==='payment-notifications') return item.key==='requests'
      ? !operations.hidden : !review.hidden && !get('accounting-proof-panel').hidden;
    if (panel.id==='treasury-account-area' && item.key==='accounts' && treasury.dataset.role==='accounting') return false;
    if (panel.id==='master-review-backup-mount') return !!panel.querySelector('section:not([hidden]),details:not([hidden])');
    if (panel.id==='beneficiary-review-area') return ['finance','treasury'].includes(panel.dataset.role);
    if (panel===finance) return panel.dataset.reviewStage===item.key;
    return true;
  }

  function button(container,label,action) {
    const node = document.createElement('button');
    node.type = 'button';
    node.textContent = label;
    node.onclick = action;
    container.append(node);
    return node;
  }

  for (const item of stages) {
    item.button = button(nav,item.label,() => {
      if (active!==item.key) selected = undefined;
      active = item.key;
      render(true);
    });
    for (const section of item.sections) {
      section.button = button(secondary,section.label,() => {
        active = item.key;
        selected = section.key;
        render(true);
      });
    }
  }

  function render(interactive = false) {
    const visible = stages.filter(item=>item.sections.some(section=>section.ids.some(id=>available(get(id),item))));
    const preferred = ['system','requests','initial','final','handoff','proof'];
    const fallback = preferred.map(key=>visible.find(item=>item.key===key)).find(Boolean);
    const item = visible.find(item=>item.key===active) ?? fallback ?? visible[0];
    const children = item?.sections.filter(section=>section.ids.some(id=>available(get(id),item))) ?? [];
    const child = children.find(section=>section.key===selected) ?? children[0];
    for (const parent of stages) {
      parent.button.hidden = !visible.includes(parent);
      parent.button.setAttribute('aria-pressed',String(parent===item));
      for (const section of parent.sections) {
        section.button.hidden = !children.includes(section);
        section.button.setAttribute('aria-pressed',String(section===child));
      }
    }
    get('pras-stage-bar').hidden = !child;
    heading.hidden = !child;
    secondary.hidden = !child;
    if (!child) {
      previousMaster = undefined;
      previousFunctional = undefined;
      if (frame.hasAttribute('src')) frame.removeAttribute('src');
      return;
    }
    heading.textContent = item.label;
    root.dataset.prasStage = item.key;
    const shown = new Set(child.ids.map(get).filter(panel=>available(panel,item)));
    for (const panel of panels) {
      const on = shown.has(panel);
      const activated = on && panel.hasAttribute('data-pras-off');
      panel.toggleAttribute('data-pras-off',!on);
      if (on && (activated || interactive || !root.dataset.prasReady) && panel.tagName==='DETAILS') panel.open = true;
      if (!on && panel.tagName==='DETAILS' && panel.open) panel.open = false;
    }
    root.dataset.prasReady = 'yes';
    review.toggleAttribute('data-pras-off',![...shown].some(panel=>review.contains(panel)));
    treasury.toggleAttribute('data-pras-off',![...shown].some(panel=>treasury.contains(panel)));
    get('review-heading').textContent = child.key==='review' && item.key==='beneficiaries' ? 'Beneficiary Review' : 'Company Queue';
    const masterSection = child.key==='budgets' ? 'centers' : child.key;
    const currentMaster = shown.has(master) ? masterSection : undefined;
    if (currentMaster && currentMaster!==previousMaster) master.dispatchEvent(new CustomEvent('pras-register',{detail:currentMaster}));
    previousMaster = currentMaster;
    const functional = get('pras-functional-configuration');
    const functionalSection = shown.has(functional) ? child.key : undefined;
    if (functionalSection && previousFunctional!==functionalSection) {
      functional.dispatchEvent(new CustomEvent('pras-functional-section',{detail:functionalSection}));
    }
    previousFunctional = functionalSection;
    if (shown.has(get('pras-user-setup')) && !frame.hasAttribute('src')) frame.src = './user-admin.html?embed=pras';
    if (interactive) {
      history.replaceState(history.state,'','#'+item.key+'/'+child.key);
      heading.focus({preventScroll:true});
    }
  }

  const sources = [...panels,review,treasury,root,operations];
  const observer = new MutationObserver(records => {
    if (records.some(record => sources.includes(record.target)
      || record.target.nodeType===1 && record.target.closest('#master-review-backup-mount'))) render();
  });
  observer.observe(root,{subtree:true,childList:true,attributes:true,attributeFilter:['hidden','data-review-stage','data-role']});
  render();
})();
