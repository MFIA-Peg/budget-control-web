(function (root) {
  'use strict';
  function summary(advisory, language) {
    const rows=Array.isArray(advisory) ? advisory : [advisory];
    const ar=String(language||'').toLowerCase().startsWith('ar');
    return rows.flatMap(row=>{
      if (!row || !['over_budget','missing_budget'].includes(row.state)) return [];
      const shortfall = typeof row.shortfall_sar === 'string' &&
        /^[0-9]{1,16}(\.[0-9]{1,2})?$/.test(row.shortfall_sar)
        ? row.shortfall_sar : '';
      if (row.state==='missing_budget') return [ar
        ? 'خارج الموازنة: لا يوجد بند معتمد. يمكن متابعة الموافقة.'
        : 'Outside budget: no approved budget line. Approval can continue.'];
      if (ar) return [shortfall ? 'خارج الموازنة بمبلغ '+shortfall+' ريال. يمكن متابعة الموافقة.'
        : 'خارج الموازنة. يمكن متابعة الموافقة.'];
      return [shortfall ? 'Outside budget by SAR '+shortfall+'. Approval can continue.'
        : 'Outside budget. Approval can continue.'];
    });
  }
  function element(advisory) {
    const messages=summary(advisory,document.documentElement.lang);
    if (!messages.length) return null;
    const node=document.createElement('ul');
    node.className='pras-budget-advisory';
    node.setAttribute('aria-label',String(document.documentElement.lang).startsWith('ar')?'تنبيه الموازنة':'Budget advisory');
    for (const message of messages) {
      const row=document.createElement('li');
      row.textContent=message;
      node.append(row);
    }
    return node;
  }
  const api={summary,element};
  if (typeof module!=='undefined' && module.exports) module.exports=api;
  if (root) root.PrasBudgetAdvisory=api;
})(typeof window==='undefined' ? null : window);
