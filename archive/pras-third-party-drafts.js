window.createPrasThirdPartyDrafts = ({rpc,feedback,fillSelect,draftForm,draftDialog}) => {
  const $ = id => document.querySelector(id);
  const {company,third_party:enabled,original_search:search,original_beneficiary:original,third_party_reason:reason} = draftForm.elements;
  const status = '#draft-third-party-feedback';
  let sequence = 0;
  let timer;

  function toggle() {
    const active = enabled.checked;
    $('#draft-third-party-fields').hidden = !active;
    for (const control of [search,original,reason]) control.disabled = !active;
    original.required = reason.required = active;
  }

  function reset() {
    ++sequence;
    clearTimeout(timer);
    enabled.checked = false;
    search.value = reason.value = '';
    original.replaceChildren();
    toggle();
    feedback(status,'');
  }

  async function load(preserve) {
    const id = ++sequence;
    if (!enabled.checked || !draftDialog.open) return;
    const selected = company.value;
    feedback(status,selected ? 'Loading approved beneficiaries…' : 'Select a company first.');
    try {
      const items = selected ? await rpc('third_party_originals',{p_company:selected,p_query:search.value}) : [];
      if (id!==sequence || !draftDialog.open || !enabled.checked) return;
      const options = items.map(item => [item.id,item.reference + ' · ' + item.name]);
      if (preserve && !options.some(([key]) => key===preserve[0])) options.unshift(preserve);
      fillSelect(original,options,'Select original beneficiary',preserve?.[0]);
      feedback(status,options.length ? '' : 'No eligible original beneficiary matches.');
    } catch (error) {
      if (id===sequence && draftDialog.open) feedback(status,error.message,true);
    }
  }

  function open(record) {
    reset();
    if (!record?.third_party_original_id) return;
    enabled.checked = true;
    reason.value = record.third_party_reason || '';
    toggle();
    const previous = [record.third_party_original_id,record.third_party_original_name || 'Previous original beneficiary'];
    fillSelect(original,[previous],'Select original beneficiary',previous[0]);
    void load(previous);
  }

  function changeCompany() {
    ++sequence;
    search.value = '';
    original.replaceChildren();
    if (enabled.checked) void load();
  }

  enabled.onchange = () => {
    ++sequence;
    toggle();
    if (enabled.checked) void load();
    else feedback(status,'');
  };
  search.oninput = () => {
    ++sequence;
    clearTimeout(timer);
    const previous = original.value ? [original.value,original.selectedOptions[0].textContent] : null;
    timer = setTimeout(() => { void load(previous); },250);
  };
  return {open,reset,changeCompany};
};
