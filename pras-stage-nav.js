(() => {
  const root = document.querySelector('#pras-stages');
  const operations = document.querySelector('#pras-operations');
  const nav = document.querySelector('#pras-stage-nav');
  const heading = document.querySelector('#pras-stage-heading');
  const review = document.querySelector('#beneficiary-review');
  const finance = document.querySelector('#payment-finance-queue');
  const treasury = document.querySelector('#treasury-panel');
  const get = id => document.getElementById(id);
  const stages = [
    { key:'system', label:'System Administration', ids:['pras-user-setup','requester-access','review-settings','pras-session-audit','master-review-backup-mount'] },
    { key:'company', label:'Companies, Departments & Cost Centers', ids:['company-settings','project-cost-centers','payment-budget','payment-approval-policy','approver-limits','fiscal-periods','fx-payment-policy'] },
    { key:'accounts', label:'Banks & Cash Boxes', ids:['pras-treasury-settings','treasury-account-area','internal-transfers','fx-rate-panel'] },
    { key:'beneficiaries', label:'Beneficiaries', ids:['beneficiary-registry','beneficiary-review-area','bank-queue','beneficiary-payment-holds'] },
    { key:'requests', label:'Payment Requests', ids:['pras-requester-panel','payment-notifications','payment-backup-panel'] },
    { key:'initial', label:'Initial Approval', ids:['payment-finance-queue'] },
    { key:'final', label:'Final Approval', ids:['payment-finance-queue'] },
    { key:'handoff', label:'Treasury Submission', ids:['treasury-payment-section','treasury-handoff-panel'] },
    { key:'bank', label:'Bank Authorization', ids:['bank-authorization-panel'] },
    { key:'proof', label:'Payment Proof', ids:['execution-panel','accounting-proof-panel','payment-notifications'] },
    { key:'reports', label:'Reports', ids:['payment-reports','treasury-account-area'] }
  ];
  const panels = [...new Set(stages.flatMap(stage => stage.ids))].map(get);
  let active = location.hash.slice(1);

  function available(panel, stage) {
    if (panel.hidden || (operations.hidden && operations.contains(panel)) || (review.contains(panel) && review.hidden) || (treasury.contains(panel) && treasury.hidden)) return false;
    if (panel.id === 'payment-notifications') return stage.key === 'requests'
      ? !operations.hidden : !review.hidden && !get('accounting-proof-panel').hidden;
    if (panel.id === 'treasury-account-area' && stage.key === 'accounts' && treasury.dataset.role === 'accounting') return false;
    if (panel.id === 'pras-user-setup') return !get('company-settings').hidden && !get('pras-requester-panel').hidden;
    if (panel.id === 'master-review-backup-mount') return !!panel.querySelector('section:not([hidden]),details:not([hidden])');
    if (panel.id === 'beneficiary-review-area') return panel.dataset.role === 'finance' || panel.dataset.role === 'treasury';
    if (panel === finance) return panel.dataset.reviewStage === stage.key;
    return true;
  }

  for (const stage of stages) {
    const button = document.createElement('button');
    button.type = 'button';
    button.textContent = stage.label;
    button.onclick = () => {
      active = stage.key;
      render(true);
    };
    stage.button = button;
    nav.append(button);
  }

  function render(select = false) {
    const visible = stages.filter(stage => stage.ids.some(id => available(get(id),stage)));
    const preferred = ['system','requests','initial','final','handoff','proof'];
    const fallback = preferred.map(key => visible.find(item => item.key === key)).find(Boolean);
    const stage = visible.find(item => item.key === active) ?? fallback ?? visible[0];
    for (const item of stages) {
      item.button.hidden = !visible.includes(item);
      item.button.setAttribute('aria-pressed',String(item===stage));
    }
    if (!stage) {
      get('pras-stage-bar').hidden = true;
      heading.hidden = true;
      return;
    }
    get('pras-stage-bar').hidden = false;
    heading.hidden = false;
    heading.textContent = stage.label;
    root.dataset.prasStage = stage.key;
    const shown = new Set(stage.ids.map(get).filter(panel => available(panel,stage)));
    for (const panel of panels) {
      const on = shown.has(panel);
      const activated = on && panel.hasAttribute('data-pras-off');
      panel.toggleAttribute('data-pras-off',!on);
      if (on && (activated || select || !root.dataset.prasReady) && panel.tagName === 'DETAILS') panel.open = true;
      if (!on && panel.tagName === 'DETAILS' && panel.open) panel.open = false;
    }
    root.dataset.prasReady = 'yes';
    review.toggleAttribute('data-pras-off',![...shown].some(panel => review.contains(panel)));
    treasury.toggleAttribute('data-pras-off',![...shown].some(panel => treasury.contains(panel)));
    get('review-heading').textContent = stage.key === 'beneficiaries' ? 'Beneficiary Review' : 'Company Queue';
    if (select) {
      history.replaceState(history.state,'','#'+stage.key);
      heading.focus({preventScroll:true});
    }
  }

  const sources = [...panels,review,treasury,root,operations];
  const observer = new MutationObserver(records => {
    if (records.some(record => sources.includes(record.target) || record.target.nodeType === 1 && record.target.closest('#master-review-backup-mount'))) render();
  });
  observer.observe(root,{subtree:true,childList:true,attributes:true,attributeFilter:['hidden','data-review-stage','data-role']});
  render();
})();
