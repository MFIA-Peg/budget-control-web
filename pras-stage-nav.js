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
  const movements = get('pras-movements');
  const workflow = [
    stage('requests','Request Creators','المنشئين',
      pane('drafts','Payment Requests','طلبات الدفع','pras-requester-panel'),
      pane('corrections','Returned Bank Files','ملفات الدفعات المعادة','bank-corrections-panel'),
      pane('cash','Cash Advances','العهد النقدية','pras-cash-batches'),
      pane('register','Beneficiary Register','تعريف المستفيدين','beneficiary-registry'),
      pane('notifications','Notifications','الإشعارات','payment-notifications'),
      pane('backup','Act on Behalf','العمل بالنيابة','payment-backup-panel')),
    stage('project','Project Manager','مدير المشروع',
      pane('manager','Bank Requests','طلبات بنكية','pras-manager-payments'),
      pane('cash','Cash Batches','باتشات نقدية','pras-cash-batches')),
    stage('department','Department Manager','مدير الإدارة',
      pane('manager','Bank Requests','طلبات بنكية','pras-manager-payments'),
      pane('cash','Cash Batches','باتشات نقدية','pras-cash-batches')),
    stage('cash','Cash Treasury','الخزينة النقدية',pane('cash','Cash Batches','الباتشات النقدية','pras-cash-batches')),
    stage('handoff','Bank Transactions','حركات البنوك',
      pane('allocation','Allocate Funds','تخصيص السيولة','treasury-payment-section'),
      pane('confirmation','Record Bank Transaction','تسجيل العملية البنكية','treasury-handoff-panel'),
      pane('records','Payment Tracking and Proof','متابعة الصرف وإرفاق الإثبات','execution-panel'),
      pane('payees','Beneficiaries and Bank Accounts','المستفيدون والحسابات البنكية','beneficiary-registry','bank-queue')),
    stage('initial','Finance','الإدارة المالية',
      pane('queue','Review Bank Requests','مراجعة الطلبات البنكية','payment-finance-queue'),
      pane('authorization','Initial Bank Authorization','الاعتماد البنكي الأولي','bank-authorization-panel'),
      pane('cash','Approve Cash Batches','اعتماد الباتشات النقدية','pras-cash-batches')),
    stage('final','Final Approver','المعمّد النهائي',pane('queue','Final Approval Queue','طلبات الاعتماد النهائي','payment-finance-queue')),
    stage('accounting','Accounting','المحاسبة',
      pane('audit','Audit Cash Batches','تدقيق الباتشات النقدية','pras-cash-batches'),
      pane('cash','Batches for External Posting','باتشات للتسجيل الخارجي','pras-cash-batches'),
      pane('records','Bank Payment Proof','إثباتات الصرف البنكي','accounting-proof-panel'),
      pane('notifications','Notifications','الإشعارات','payment-notifications')),
    stage('reports','Reports','التقارير',
      pane('payments','Payment Reports','تقارير المدفوعات','payment-reports'),
      pane('accounts','Account Statements and Reconciliation','كشوف الحسابات والتسويات','treasury-account-area'))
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
      pane('policy','Approval Settings','إعدادات الاعتماد','payment-approval-policy','approver-limits','fx-payment-policy')),
    stage('accounts','Banks & Cash Boxes','البنوك والصناديق النقدية',
      pane('register','Bank and Cash Accounts','حسابات البنوك والصناديق','treasury-account-area'),
      pane('transfers','Treasury Transfers','تحويلات الخزينة','internal-transfers'),
      pane('rates','Exchange Rates','أسعار الصرف','fx-rate-panel')),
    stage('beneficiaries','Beneficiaries','المستفيدون',
      pane('banks','Beneficiary Bank Accounts','الحسابات البنكية للمستفيدين','bank-queue'),
      pane('holds','Payment Holds','إيقاف المدفوعات','beneficiary-payment-holds'))
  ];
  const panels = [...new Set(stages.flatMap(item=>item.sections.flatMap(section=>section.ids)))].map(get);
  const [initial,initialSection] = location.hash.slice(1).split('/');
  const previousLimitsLink = initial==='accounts' && initialSection==='limits';
  let active = initial==='company' || previousLimitsLink ? 'system' : initial;
  let selected = previousLimitsLink ? 'treasury_limits' : initial==='company' ? 'companies' : initialSection;
  const redirects = {
    'beneficiaries/register':['requests','register'], 
    'requests/manager':['department','manager'], 'bank/queue':['initial','authorization'],
    'system/units':['system','departments'], 'system/centers':['system','budgets'],
    'proof/records':['handoff','records'], 'proof/notifications':['accounting','notifications']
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
    if (panel.id==='beneficiary-registry') return item.key==='handoff'
      ? panel.dataset.bankAccess==='yes' : !operations.hidden;
    if (panel.id==='pras-cash-batches' || panel.id==='pras-manager-payments') {
      return panel.dataset.ready==='yes';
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
    item.button = button(workflow.includes(item) ? movements : nav,label(item),() => navigate(item.key));
    for (const section of item.sections) {
      section.button = button(secondary,label(section),() => navigate(item.key,section.key));
    }
  }

  const flowMenus = [
    [get('pras-bank-flow'), [
      ['requests','drafts','Creator','المنشئ'], ['project','manager','Project Manager','مدير المشروع'],
      ['department','manager','Department Manager','مدير القسم'], ['initial','queue','Finance Review','مراجعة المدير المالي'],
      ['handoff','allocation','Bank Officer','مسؤول البنوك'], ['initial','authorization','Finance Bank Approval','اعتماد المدير المالي'],
      ['handoff','records','Bank Execution & Final Bank Approval','مسؤول البنوك والتعميد النهائي في البنك'],
      ['accounting','records','Accounting','المحاسبة']
    ]],
    [get('pras-cash-flow'), [
      ['requests','cash','Creator','المنشئ'], ['project','cash','Project Manager','مدير المشروع'],
      ['department','cash','Department Manager','مدير القسم'], ['cash','cash','Treasury','الخزينة'],
      ['accounting','audit','Accounting Review','تدقيق المحاسبة'], ['initial','cash','Finance Approval','اعتماد المدير المالي'],
      ['accounting','cash','Accounting Posting','التسجيل المحاسبي']
    ]]
  ];
  for (const [container, links] of flowMenus) for (const link of links) {
    link.push(button(container,language==='ar' ? link[3] : link[2],() => navigate(link[0],link[1])));
  }

  function render(interactive = false) {
    const ready = !operations.hidden || !review.hidden || get('pras-cash-batches').dataset.ready==='yes';
    const visible = stages.filter(item=>(ready && workflow.includes(item)) || item.sections.some(section=>section.ids.some(id=>available(get(id),item))));
    const preferred = ['requests','system','initial','final','handoff','accounting'];
    const fallback = preferred.map(key=>visible.find(item=>item.key===key && item.sections.some(section=>section.ids.some(id=>available(get(id),item))))).find(Boolean);
    const item = visible.find(item=>item.key===active) ?? fallback ?? visible[0];
    const children = item?.sections.filter(section=>section.ids.some(id=>available(get(id),item))) ?? [];
    const child = children.find(section=>section.key===selected) ?? children[0];
    currentItem = item?.key;
    currentSection = child?.key;
    for (const [,links] of flowMenus) for (const [stageId,sectionId,,,control] of links) {
      const target = stages.find(stage=>stage.key===stageId);
      const section = target.sections.find(pane=>pane.key===sectionId);
      control.disabled = !section.ids.some(id=>available(get(id),target));
      control.setAttribute('aria-pressed',String(stageId===currentItem && sectionId===currentSection));
    }
    for (const parent of stages) {
      parent.button.hidden = !visible.includes(parent);
      parent.button.setAttribute('aria-pressed',String(parent===item));
      for (const section of parent.sections) {
        section.button.hidden = !children.includes(section);
        section.button.setAttribute('aria-pressed',String(section===child));
      }
    }
    get('pras-stage-bar').hidden = !item;
    get('pras-no-work').hidden = !item || !!child;
    heading.hidden = !child;
    secondary.hidden = !child;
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
    for (const id of ['pras-cash-batches','pras-manager-payments']) {
      const panel = get(id);
      if (shown.has(panel)) {
        const scope = item.key==='accounting' ? child.key==='audit' ? 'audit' : 'posting' : item.key;
        if (panel.dataset.scope!==scope || interactive) {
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
    for (const node of [nav,movements,secondary,heading,backButton,get('pras-movement-title'),get('pras-no-work'),
      get('pras-heading'),get('pras-home'),get('sign-out'),get('new-beneficiary'),get('draft-add-beneficiary'),get('review-heading')]) {
      node.lang = language;
      node.dir = direction;
    }
    const translate = (id,en,ar) => { get(id).textContent = arabic ? ar : en; };
    translate('pras-heading','Payments Management (PRAS)','إدارة المدفوعات (PRAS)');
    translate('pras-home','Workspace Home','الصفحة الرئيسية');
    translate('sign-out','Sign out','تسجيل الخروج');
    translate('pras-back','Back','رجوع');
    translate('pras-movement-title','Workflow','قائمة الحركات');
    translate('pras-bank-flow-title','Bank payments','الدفع البنكي');
    translate('pras-cash-flow-title','Cash advances','العهد النقدية');
    for (const [container,links] of flowMenus) {
      container.dir = direction;
      for (const [,,en,ar,control] of links) control.textContent = arabic ? ar : en;
    }
    translate('pras-no-work','No actions are available for your account in this section.','لا توجد حركات متاحة لحسابك في هذا القسم حاليًا.');
    translate('new-beneficiary','+ Add Beneficiary','+ إضافة مستفيد');
    translate('draft-add-beneficiary','+ Add Beneficiary','+ إضافة مستفيد');
    nav.setAttribute('aria-label',arabic ? 'الأقسام الرئيسية' : 'Main sections');
    movements.setAttribute('aria-label',arabic ? 'قائمة الحركات' : 'Workflow');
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
  observer.observe(root,{subtree:true,childList:true,attributes:true,attributeFilter:['hidden','data-review-stage','data-role','data-ready']});
  render();
})();
