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
  const pane = (key,en,ar,...ids) => ({key,en,ar,ids});
  const stage = (key,en,ar,...sections) => ({key,en,ar,sections});
  const languageButton = get('pras-language');
  const backButton = get('pras-back');
  const languageKey = 'pras-ui-language';
  let language = 'en';
  try {
    if (localStorage.getItem(languageKey)==='ar') language = 'ar';
  } catch {}
  const label = entry => entry[language];
  const accountingTabs = get('pras-accounting-tabs');
  let accountingCategory = 'cash';
  const workflow = [
    stage('requests','Creator','المنشئ',
      pane('drafts','Drafts','المسودات','pras-requester-panel','pras-cash-batches'),
      pane('sent','Sent Payments','الحركات المرسلة','pras-requester-panel','pras-cash-batches'),
      pane('returned','Returned Payments','الحركات المعادة','pras-requester-panel','pras-cash-batches','bank-corrections-panel')),
    stage('project','Project Manager','مدير المشروع',
      pane('review','Pending Review','بانتظار المراجعة','pras-manager-payments','pras-cash-batches')),
    stage('department','Department Manager','مدير القسم',
      pane('review','Pending Review','بانتظار المراجعة','pras-manager-payments','pras-cash-batches')),
    stage('initial','Finance Manager','المدير المالي',
      pane('queue','Spending Approval','الموافقة على الصرف','payment-finance-queue','pras-cash-batches'),
      pane('authorization','Bank Authorization','اعتماد الصرف في البنك','bank-authorization-panel')),
    stage('handoff','Bank Officer','مسؤول البنوك',
      pane('incoming','For Bank Upload','الحركات للرفع على البنك','treasury-payment-section','treasury-handoff-panel'),
      pane('sent','Sent for Bank Authorization','المرسلة للاعتماد البنكي','bank-sent-panel','execution-panel')),
    stage('cash','Treasury','الخزينة',pane('cash','For Cash Payout','بانتظار الصرف النقدي','pras-cash-batches')),
    stage('final','Final Approver','المعمّد النهائي',pane('queue','Final Approval Queue','طلبات الاعتماد النهائي','payment-finance-queue')),
    stage('accounting','Accounting','المحاسبة',
      pane('audit','Cash Review','المراجعة النقدية','pras-cash-batches'),
      pane('posting','Cash Posting','التسجيل النقدي','pras-cash-batches'),
      pane('records','Bank Posting','التسجيل البنكي','accounting-proof-panel')),
    stage('reports','Reports','التقارير',
      pane('payments','Bank Payments and History','المدفوعات البنكية ومسارها','payment-reports'),
      pane('cash','Cash Payments and History','الدفعات النقدية ومسارها','pras-cash-batches'),
      pane('accounts','Bank and Treasury Statements','كشوف البنوك والخزينة','treasury-account-area'),
      pane('notifications','Notifications','الإشعارات','payment-notifications'))
  ];
  const stages = [
    ...workflow,
    stage('system','System Administration','إدارة النظام',
      pane('companies','Companies','الشركات','pras-master-data'),
      pane('departments','Departments','الأقسام','pras-master-data'),
      pane('projects','Projects','المشاريع','pras-master-data'),
      pane('users','Users','المستخدمون','pras-user-setup'),
      pane('assignments','User Assignments','تعيينات المستخدمين','pras-functional-configuration'),
      pane('roles','Functional Roles','الأدوار الوظيفية','pras-functional-configuration'),
      pane('banks','Bank Accounts','حسابات البنوك','pras-master-data'),
      pane('cash_boxes','Cash Boxes','الصناديق النقدية','pras-master-data'),
      pane('treasury_limits','Treasury Account Limits','حدود حسابات الخزينة','pras-treasury-settings'),
      pane('access','Access and Roles','الوصول والأدوار','requester-access','review-settings','pras-line-managers','master-review-backup-mount'),
      pane('audit','Session Audit','تدقيق الجلسات','pras-session-audit'),
      pane('budgets','Budgets and Periods','الميزانيات والفترات','payment-budget','fiscal-periods','pras-master-data','project-cost-centers'),
      pane('policy','Approval Settings','إعدادات الاعتماد','payment-approval-policy','approver-limits','fx-payment-policy'),
      pane('backup','Act on Behalf','العمل بالنيابة','payment-backup-panel')),
    stage('accounts','Banks & Cash Boxes','البنوك والصناديق النقدية',
      pane('register','Bank and Cash Accounts','حسابات البنوك والصناديق','treasury-account-area'),
      pane('transfers','Treasury Transfers','تحويلات الخزينة','internal-transfers'),
      pane('rates','Exchange Rates','أسعار الصرف','fx-rate-panel')),
    stage('beneficiaries','Beneficiaries','المستفيدون',
      pane('register','Registry','سجل المستفيدين','beneficiary-registry'),
      pane('banks','Beneficiary Bank Accounts','الحسابات البنكية للمستفيدين','bank-queue'),
      pane('holds','Payment Holds','إيقاف المدفوعات','beneficiary-payment-holds'))
  ];
  const panels = [...new Set(stages.flatMap(item=>item.sections.flatMap(section=>section.ids)))].map(get);
  const [initial,initialSection] = location.hash.slice(1).split('/');
  const previousLimitsLink = initial==='accounts' && initialSection==='limits';
  let active = initial==='company' || previousLimitsLink ? 'system' : initial;
  let selected = previousLimitsLink ? 'treasury_limits' : initial==='company' ? 'companies' : initialSection;
  const redirects = {
    'requests/register':['beneficiaries','register'], 'handoff/payees':['beneficiaries','register'], 
    'requests/manager':['department','review'], 'bank/queue':['initial','authorization'],
    'system/units':['system','departments'], 'system/centers':['system','budgets'],
    'proof/records':['handoff','sent'], 'proof/notifications':['reports','notifications'],
    'handoff/allocation':['handoff','incoming'], 'handoff/confirmation':['handoff','incoming'], 'handoff/records':['handoff','sent'],
    'project/manager':['project','review'], 'department/manager':['department','review'], 'accounting/cash':['accounting','posting'],
    'requests/corrections':['requests','returned']
  };
  const route = redirects[initial+'/'+initialSection];
  if (route) [active,selected] = route;
  let previousMaster;
  let previousFunctional;
  let currentItem;
  let currentSection;
  const previousViews = [];

  function available(panel,item) {
    if (panel.hidden || (operations.hidden && operations.contains(panel))
      || (review.hidden && review.contains(panel)) || (treasury.hidden && treasury.contains(panel))) return false;
    if (panel.id==='beneficiary-registry') return panel.dataset.bankAccess==='yes' || !operations.hidden;
    if (panel.id==='pras-cash-batches' || panel.id==='pras-manager-payments') {
      return panel.dataset.ready==='yes' && (panel.dataset.roles || '').split(' ').includes(item.key);
    }
    if (panel.id==='payment-notifications') return item.key==='requests'
      ? !operations.hidden : !review.hidden && !get('accounting-proof-panel').hidden;
    if (panel.id==='treasury-account-area' && item.key==='accounts' && treasury.dataset.role==='accounting') return false;
    if (panel.id==='master-review-backup-mount') return !!panel.querySelector('section:not([hidden]),details:not([hidden])');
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

  function navigate(item, section) {
    if (currentItem===item && (!section || currentSection===section)) return;
    if (currentItem) previousViews.push([currentItem,currentSection]);
    active = item;
    selected = section;
    render(true);
  }

  backButton.onclick = () => {
    const previous = previousViews.pop();
    if (!previous) {
      location.assign('./');
      return;
    }
    [active,selected] = previous;
    render(true);
  };

  for (const item of stages) {
    item.button = button(nav,label(item),() => navigate(item.key));
    for (const section of item.sections) {
      section.button = button(secondary,label(section),() => navigate(item.key,section.key));
    }
  }

  const accountingButtons = [
    ['cash','Cash Payments','الدفعات النقدية','audit'],
    ['bank','Bank Payments','الدفعات البنكية','records']
  ].map(([key,en,ar,section]) => ({key,en,ar,control:button(accountingTabs,en,()=>navigate('accounting',section))}));

  function render(interactive = false) {
    const visible = stages.filter(item=>item.sections.some(section=>section.ids.some(id=>available(get(id),item))));
    const preferred = ['requests','system','initial','final','handoff','accounting'];
    const fallback = preferred.map(key=>visible.find(item=>item.key===key && item.sections.some(section=>section.ids.some(id=>available(get(id),item))))).find(Boolean);
    const item = visible.find(item=>item.key===active) ?? fallback ?? visible[0];
    let children = item?.sections.filter(section=>section.ids.some(id=>available(get(id),item))) ?? [];
    if (item?.key==='accounting') {
      if (selected && children.some(section=>section.key===selected)) accountingCategory = selected==='records' ? 'bank' : 'cash';
      if (!children.some(section=>(section.key==='records') === (accountingCategory==='bank'))) {
        accountingCategory = accountingCategory==='bank' ? 'cash' : 'bank';
      }
    }
    const accounting = item?.key==='accounting';
    accountingTabs.hidden = !accounting;
    for (const entry of accountingButtons) {
      entry.control.hidden = !children.some(section=>(section.key==='records') === (entry.key==='bank'));
      entry.control.setAttribute('aria-pressed',String(entry.key===accountingCategory));
    }
    if (accounting) children = children.filter(section=>(section.key==='records') === (accountingCategory==='bank'));
    const child = children.find(section=>section.key===selected) ?? children[0];
    currentItem = item?.key;
    currentSection = child?.key;
    for (const parent of stages) {
      parent.button.hidden = !visible.includes(parent);
      parent.button.setAttribute('aria-pressed',String(parent===item));
      for (const section of parent.sections) {
        section.button.hidden = !children.includes(section);
        section.button.setAttribute('aria-pressed',String(section===child));
      }
    }
    get('pras-stage-bar').hidden = !item;
    get('pras-work-company').hidden = review.hidden || (!accounting && !['initial','final','handoff','reports','accounts','system','beneficiaries'].includes(item?.key));
    get('pras-no-work').hidden = !item || !!child;
    heading.hidden = !child;
    secondary.hidden = !child || children.length===1;
    if (!child) {
      for (const panel of panels) panel.toggleAttribute('data-pras-off',true);
      review.toggleAttribute('data-pras-off',true);
      treasury.toggleAttribute('data-pras-off',true);
      if (interactive && item) history.replaceState(history.state,'','#'+item.key);
      previousMaster = undefined;
      previousFunctional = undefined;
      if (frame.hasAttribute('src')) frame.removeAttribute('src');
      return;
    }
    heading.textContent = label(item);
    root.dataset.prasStage = item.key;
    root.dataset.prasSection = child.key;
    if (interactive && workflow.includes(item)) item.button.scrollIntoView?.({block:'nearest',inline:'nearest'});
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
    updateReviewHeading();
    const currentMaster = shown.has(master) ? child.key==='budgets' ? 'centers' : child.key : undefined;
    if (currentMaster && currentMaster!==previousMaster) master.dispatchEvent(new CustomEvent('pras-register',{detail:currentMaster}));
    previousMaster = currentMaster;
    const functional = get('pras-functional-configuration');
    const functionalSection = shown.has(functional) ? child.key : undefined;
    if (functionalSection && previousFunctional!==functionalSection) {
      functional.dispatchEvent(new CustomEvent('pras-functional-section',{detail:functionalSection}));
    }
    previousFunctional = functionalSection;
    for (const id of ['pras-cash-batches','pras-manager-payments','pras-requester-panel']) {
      const panel = get(id);
      if (shown.has(panel)) {
        const scope = item.key==='requests' ? child.key : item.key==='accounting' ? child.key
          : item.key==='reports' ? 'history' : item.key;
        if (panel.dataset.scope!==scope) {
          panel.dataset.scope=scope;
          panel.dispatchEvent(new CustomEvent('pras-queue-scope',{detail:scope}));
        }
      } else delete panel.dataset.scope;
    }
    if (shown.has(get('pras-user-setup')) && !frame.hasAttribute('src')) frame.src = './user-admin.html?embed=pras';
    if (interactive) {
      history.replaceState(history.state,'','#'+item.key+'/'+child.key);
      heading.focus({preventScroll:true});
    }
  }

  function updateReviewHeading() {
    get('review-heading').textContent = language==='ar' ? 'قائمة أعمال الشركة' : 'Company Queue';
  }

  function applyLanguage() {
    const arabic = language==='ar';
    const direction = arabic ? 'rtl' : 'ltr';
    for (const node of [nav,accountingTabs,secondary,heading,backButton,get('pras-no-work'),
      get('pras-heading'),get('pras-home'),get('sign-out'),get('new-beneficiary'),get('draft-add-beneficiary'),get('review-heading')]) {
      node.lang = language;
      node.dir = direction;
    }
    const translate = (id,en,ar) => { get(id).textContent = arabic ? ar : en; };
    translate('pras-heading','Payments Management (PRAS)','إدارة المدفوعات (PRAS)');
    translate('pras-home','Workspace Home','الصفحة الرئيسية');
    translate('sign-out','Sign out','تسجيل الخروج');
    translate('pras-back','Back','رجوع');
    translate('pras-no-work','No actions are available for your account in this section.','لا توجد حركات متاحة لحسابك في هذا القسم حاليًا.');
    translate('new-beneficiary','+ Add Beneficiary','+ إضافة مستفيد');
    translate('draft-add-beneficiary','+ Add Beneficiary','+ إضافة مستفيد');
    nav.setAttribute('aria-label',arabic ? 'الأقسام الرئيسية' : 'Main sections');
    for (const entry of accountingButtons) entry.control.textContent = label(entry);
    translate('new-draft','+ Add Payment','+ إضافة طلب دفع');
    translate('drafts-title','Bank Payments','الدفعات البنكية');
    translate('pras-cash-heading','Cash Payments','الدفعات النقدية');
    secondary.setAttribute('aria-label',arabic ? 'الأقسام الفرعية' : 'Subsections');
    languageButton.textContent = arabic ? 'English' : 'العربية';
    languageButton.lang = arabic ? 'en' : 'ar';
    languageButton.dir = arabic ? 'ltr' : 'rtl';
    languageButton.setAttribute('aria-label',arabic ? 'Switch to English' : 'التبديل إلى العربية');
    for (const item of stages) {
      item.button.textContent = label(item);
      if (item.key===currentItem) heading.textContent = label(item);
      for (const section of item.sections) section.button.textContent = label(section);
    }
    updateReviewHeading();
  }

  languageButton.onclick = () => {
    language = language==='en' ? 'ar' : 'en';
    try { localStorage.setItem(languageKey,language); } catch {}
    applyLanguage();
  };
  applyLanguage();

  const sources = [...panels,review,treasury,root,operations];
  const observer = new MutationObserver(records => {
    if (records.some(record => sources.includes(record.target)
      || record.target.nodeType===1 && record.target.closest('#master-review-backup-mount'))) render();
  });
  observer.observe(root,{subtree:true,childList:true,attributes:true,attributeFilter:['hidden','data-review-stage','data-role','data-ready','data-roles','data-bank-access']});
  render();
})();
