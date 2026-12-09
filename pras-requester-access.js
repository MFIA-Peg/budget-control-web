window.createPrasRequesterAccess = ({rpc,feedback,fillSelect,confirmReviewIdentity}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#requester-access');
  const form = $('#requester-access-form');
  const list = $('#requester-access-list');
  const submit = form.querySelector('[type=submit]');
  const status = '#requester-access-feedback';
  const {company,department,email,action,code} = form.elements;
  let workspace, request = 0, saving = false;

  function departments() {
    const assigned = new Set(workspace.cost_centers.filter(center => center.company_id===company.value).map(center => center.department_id));
    const options = workspace.departments.filter(item => action.value==='remove' || assigned.has(item.id));
    fillSelect(department,options.map(item => [item.id,item.name]),'Select department',department.value);
    submit.disabled = saving || !company.value || !options.length;
  }

  async function load(message = '') {
    const id = ++request;
    list.replaceChildren();
    feedback(status,'');
    if (!workspace || !company.value || !panel.open) return;
    try {
      const records = await rpc('requester_grants',{p_company:company.value});
      if (id !== request) return;
      for (const record of records) {
        const row = document.createElement('li');
        row.textContent = record.department + ' · ' + record.email;
        list.append(row);
      }
      feedback(status,message || (records.length ? '' : 'No requester access assigned for this company.'));
    } catch (error) {
      if (id === request) feedback(status,error.message,true);
    }
  }

  function reset() {
    ++request;
    workspace = undefined;
    panel.hidden = true;
    panel.open = false;
    form.reset();
    company.replaceChildren();
    department.replaceChildren();
    list.replaceChildren();
    feedback(status,'');
  }

  function configure(data) {
    if (!data.administrator) { reset(); return; }
    const selected = company.value;
    workspace = data;
    panel.hidden = false;
    fillSelect(company,data.companies.map(item => [item.id,item.code + ' · ' + item.name]),'Select company',
      selected || (data.companies.length===1 ? data.companies[0].id : ''));
    departments();
    if (selected!==company.value) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!workspace || saving) return;
    const id = request;
    const params = {p_company:company.value,p_department:department.value,p_email:email.value,p_grant:action.value==='grant'};
    saving = true;
    submit.disabled = true;
    try {
      await confirmReviewIdentity(code.value);
      if (id !== request) return;
      await rpc('set_requester_grant',params);
      if (id === request) {
        email.value = '';
        await load(params.p_grant ? 'Requester access granted.' : 'Requester access removed.');
      }
    } catch (error) {
      if (id === request) feedback(status,error.message,true);
    } finally {
      saving = false;
      code.value = '';
      if (workspace) departments();
    }
  };

  company.onchange = () => { departments(); void load(); };
  action.onchange = departments;
  panel.addEventListener('toggle',() => { if (panel.open) void load(); });
  return {configure,reset};
};
