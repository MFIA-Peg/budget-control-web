window.installPrasProjectBudgetAlerts = ({rpc,panel}) => {
  const container=panel?.querySelector('#pras-project-budget-notices');
  if (!container) return;
  let version=0;
  let scope='';
  async function refresh() {
    const run=++version;
    container.replaceChildren();
    container.hidden=true;
    if (scope!=='department') return;
    try {
      const records=await rpc('department_project_budget_notices');
      if (run!==version || scope!=='department' || !Array.isArray(records) || !records.length) return;
      const arabic=document.documentElement.lang?.startsWith('ar');
      const heading=document.createElement('h3');
      heading.textContent=arabic?'تنبيهات موازنة مشاريع القسم (للاطلاع)':'Department project budget notices (read only)';
      container.append(heading);
      for (const record of records) {
        const warning=window.PrasBudgetAdvisory?.element(record.advisory);
        if (!warning) continue;
        const line=document.createElement('div');
        const label=document.createElement('p');
        label.textContent=[record.reference,record.department,record.project].filter(Boolean).join(' · ');
        line.append(label,warning);
        container.append(line);
      }
      container.hidden=container.children.length===1;
    } catch {
      if (run===version) container.hidden=true;
    }
  }
  panel.addEventListener('pras-queue-scope',event=>{scope=event.detail; void refresh();});
  panel.querySelector('#pras-manager-refresh')?.addEventListener('click',()=>void refresh());
  return {reset(){scope='';++version;container.hidden=true;container.replaceChildren();}};
};
