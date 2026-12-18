// Build the preview and workbook from the same server-authorized records.
// No fallback to the current screen, cached reports or the import template.
window.bindScopedExport = function(button, portal, request, scope = () => ({})) {
  const columns = {
    pras: [['reference','Reference'],['department','Department'],['cost_center','Cost center'],
      ['report_date','Report date'],['status','Status'],['beneficiary','Beneficiary'],['amount_sar','SAR']],
    budget: [['ref','Reference'],['po','Purchase order'],['customer','Customer'],['project','Project'],
      ['department','Department'],['workflow','Stage'],['version','Version']],
    pricing: [['comparison_no','Comparison'],['title','Title'],['comparison_date','Date'],['status','Status']]
  }[portal];
  const dialog = document.createElement('dialog');
  dialog.dir = 'auto';
  dialog.style.cssText = 'width:min(94vw,960px);max-height:85vh;overflow:auto;border:1px solid #ccd6e1;border-radius:12px;padding:24px';
  const add = (parent,tag,text) => {
    const el = document.createElement(tag);
    el.textContent = text;
    parent.append(el);
    return el;
  };
  const close = add(dialog,'button','Close');
  close.type = 'button';
  close.style.float = 'right';
  close.onclick = () => dialog.close();
  const status = add(dialog,'p','');
  status.setAttribute('role','status');
  const download = add(dialog,'button','Download Excel');
  download.type = 'button';
  download.dataset.scopedDownload = portal;
  const preview = add(dialog,'div','');
  preview.style.cssText = 'overflow:auto;max-height:52vh;margin-top:16px';
  document.body.append(dialog);
  let generation = 0;
  dialog.onclose = () => {
    ++generation;
    download.onclick = null;
    preview.replaceChildren();
  };
  button.onclick = async () => {
    const run = ++generation;
    const params = scope();
    const current = () => run === generation && dialog.open &&
      JSON.stringify(scope()) === JSON.stringify(params);
    status.textContent = 'Preparing permitted records…';
    download.disabled = true;
    download.onclick = null;
    preview.replaceChildren();
    dialog.showModal();
    try {
      const rows = [], seen = new Set();
      let next = null;
      do {
        const page = await request({p_portal:portal,...params,
          p_after:portal === 'budget' ? next : null,
          p_page:portal === 'pras' ? Number(next || 0) : 0});
        if (!current()) throw Error();
        if (!Array.isArray(page?.records) || seen.has(page.next)) throw Error();
        for (const record of page.records) {
          rows.push(columns.map(([key]) => String(record[key] ?? '')));
        }
        next = page.next;
        seen.add(next);
      } while (next != null);
      if (!rows.length) { status.textContent = 'No records available for export.'; return; }
      const headers = columns.map(([,title])=>title);
      const table = add(preview,'table','');
      const tr = table.createTHead().insertRow();
      for (const header of headers) add(tr,'th',header);
      const body = table.createTBody();
      for (const row of rows.slice(0,100)) {
        const line = body.insertRow();
        for (const cell of row) add(line,'td',cell);
      }
      status.textContent = rows.length + ' records for export' + (rows.length>100?' · First 100 shown':'');
      download.disabled = false;
      download.onclick = async () => {
        download.disabled = true;
        try {
          if (!current()) throw Error();
          const book = new ExcelJS.Workbook();
          const sheet = book.addWorksheet('Records');
          sheet.addRow(headers).font = {bold:true};
          sheet.addRows(rows);
          sheet.columns.forEach(col=>col.width=24);
          const bytes = await book.xlsx.writeBuffer();
          if (!current()) throw Error();
          const link = document.createElement('a');
          link.href = URL.createObjectURL(new Blob([bytes],{type:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'}));
          link.download = portal+'-records.xlsx';
          link.click();
          setTimeout(()=>URL.revokeObjectURL(link.href),30000);
        } catch {
          if (run===generation) status.textContent = 'Could not download. Close and reopen the export.';
        } finally { if (current()) download.disabled = false; }
      };
    } catch {
      if (run===generation) status.textContent = 'Export unavailable. Check your session and permissions.';
    }
  };
};

{
  const pricing = document.getElementById('export-pricing');
  const budget = document.getElementById('export-budget');
  if (pricing) {
    window.bindScopedExport(pricing,'pricing',params=>rpc('scoped_export',params));
    const source=document.getElementById('saved-comparisons-shortcut');
    const sync=()=>{ pricing.hidden=source.hidden; };
    new MutationObserver(sync).observe(source,{attributes:true,attributeFilter:['hidden']});
    sync();
  }
  if (budget) {
    window.bindScopedExport(budget,'budget',params=>liveRpc('budget_v2_scoped_export',params));
  }
}
