window.createPrasProjectLinks = ({rpc,feedback,fillSelect,confirmReviewIdentity,loadWorkspace}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#project-cost-centers');
  const form = $('#project-cost-center-form');
  const {company,project,center,action,code} = form.elements;
  const submit = form.querySelector('[type=submit]');
  const list = $('#project-link-list');
  const status = '#project-link-feedback';
  let workspace, query = 0, saving = false;

  async function load(message = '') {
    const id = ++query;
    list.replaceChildren();
    feedback(status,'');
    submit.disabled = true;
    if (!workspace || !panel.open || !company.value) return;
    const previousCenter = center.value;
    const previousProject = project.value;
    const centers = workspace.cost_centers.filter(item => item.company_id===company.value && item.available);
    fillSelect(center,centers.map(item => [item.id,item.code + ' · ' + item.name]),'Select cost center',previousCenter);
    try {
      const data = await rpc('project_links',{p_company:company.value});
      if (id !== query) return;
      fillSelect(project,data.projects.map(item => [item.id,item.name]),'Select project',previousProject);
      for (const record of data.links) {
        const row = document.createElement('li');
        row.textContent = [record.project,record.center,record.department].join(' · ');
        list.append(row);
      }
      submit.disabled = !centers.length || !data.projects.length || saving;
      feedback(status,message || (data.links.length ? '' : 'No projects linked for this company.'));
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    }
  }

  function reset() {
    ++query;
    workspace = undefined;
    panel.hidden = true;
    panel.open = false;
    form.reset();
    for (const select of [company,center,project]) select.replaceChildren();
    list.replaceChildren();
    submit.disabled = true;
    feedback(status,'');
  }

  function configure(data) {
    if (!data.administrator) { reset(); return; }
    workspace = data;
    panel.hidden = false;
    const selected = company.value;
    fillSelect(company,data.companies.map(item => [item.id,item.code + ' · ' + item.name]),'Select company',
      selected || (data.companies.length===1 ? data.companies[0].id : ''));
    if (company.value!==selected) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (saving || !workspace || !company.value) return;
    const id = query;
    const payload = {p_company:company.value,p_center:center.value,p_project:project.value,p_active:action.value==='link'};
    saving = true;
    submit.disabled = true;
    try {
      await confirmReviewIdentity(code.value);
      if (id !== query) return;
      await rpc('set_project_link',payload);
      if (id !== query) return;
      void loadWorkspace();
      saving = false;
      await load('Project cost center link saved.');
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    } finally {
      code.value = '';
      saving = false;
      if (id === query) submit.disabled = false;
    }
  };
  company.onchange = () => load();
  $('#project-link-refresh').onclick = () => load();
  panel.addEventListener('toggle',() => { if (panel.open && !panel.hidden) void load(); });
  return {configure,reset};
};
