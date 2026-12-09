window.createPrasApproverLimits = ({rpc,feedback,fillSelect,confirmReviewIdentity}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#approver-limits');
  const form = $('#approver-limit-form');
  const {company,member,limit,code} = form.elements;
  const submit = form.querySelector('[type=submit]');
  const status = '#approver-limit-feedback';
  const roles = {finance:'Finance',executive_first:'Executive Approver 1',executive_second:'Executive Approver 2'};
  let records = [], selected, query = 0, saving = false;

  function selectMember() {
    selected = records.find(record => record.id===member.value);
    limit.value = selected?.limit_sar ?? '';
    limit.disabled = code.disabled = submit.disabled = !selected || saving;
  }

  async function load(message = '', keep = '') {
    const id = ++query;
    records = [];
    fillSelect(member,[],'Select approver','');
    selectMember();
    feedback(status,'');
    if (!panel.open || !company.value) return;
    try {
      const data = await rpc('approver_limits',{p_company:company.value});
      if (id !== query) return;
      records = data;
      fillSelect(member,records.map(record => [record.id,record.name + ' · ' + roles[record.role]]),'Select approver',keep);
      selectMember();
      feedback(status,message || (records.length ? '' : 'No monetary approvers are assigned to this company.'));
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    }
  }

  function reset() {
    ++query;
    records = [];
    panel.hidden = true;
    panel.open = false;
    form.reset();
    company.replaceChildren();
    member.replaceChildren();
    selectMember();
    feedback(status,'');
  }

  function configure(data) {
    if (!data.administrator) { reset(); return; }
    panel.hidden = false;
    const prior = company.value;
    fillSelect(company,data.companies.map(item => [item.id,item.code + ' · ' + item.name]),'Select company',
      prior || (data.companies.length===1 ? data.companies[0].id : ''));
    if (prior !== company.value) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!selected || saving) return;
    const id = query;
    const assignment = selected;
    const codeValue = code.value;
    const payload = {p_company:company.value,p_user:assignment.id,p_limit:limit.value || null,p_version:assignment.version};
    saving = true;
    submit.disabled = true;
    try {
      await confirmReviewIdentity(codeValue);
      if (id !== query || assignment !== selected) return;
      await rpc('set_approver_limit',payload);
      if (id === query) await load('Monetary approval limit saved.',payload.p_user);
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    } finally {
      code.value = '';
      saving = false;
      limit.disabled = code.disabled = submit.disabled = !selected;
    }
  };
  company.onchange = () => load();
  member.onchange = selectMember;
  $('#approver-limit-refresh').onclick = () => load();
  panel.addEventListener('toggle',() => { if (panel.open && !panel.hidden) void load(); });
  return {configure,reset};
};
