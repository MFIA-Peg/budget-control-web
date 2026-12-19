window.createBudgetMaterialHistory = ({ host, rpc, getScope }) => {
  const el=(tag,text)=>{const node=document.createElement(tag);if(text)node.textContent=text;return node;};
  const form=el('form'), input=el('input'), label=el('label','Material code or name '), submit=el('button','Search material history');
  const status=el('p'),results=el('ul');
  let generation=0,timer;
  input.type='search';input.required=true;input.minLength=2;input.maxLength=120;
  submit.type='submit';label.append(input);form.append(label,submit);status.setAttribute('role','status');
  host.replaceChildren(form,status,results);
  function reset(){clearTimeout(timer);++generation;input.value='';results.replaceChildren();status.textContent='';submit.disabled=false;}
  form.onsubmit=async e=>{
    e.preventDefault();
    clearTimeout(timer);
    const scope=getScope(),order=scope?.order,department=scope?.department;
    const id=++generation;results.replaceChildren();
    if(!order||!department){status.textContent='Select a purchase request and department first.';submit.disabled=false;return;}
    status.textContent='Searching…';submit.disabled=true;
    try {
      const rows=await rpc('project_budget_material_history',{p_order:order,p_department:department,
        p_query:input.value.trim(),p_unit:scope.unit||null,p_currency:scope.currency||null});
      if(id!==generation)return;
      const now=getScope();
      if(now?.order!==order||now?.department!==department||now?.unit!==scope.unit||now?.currency!==scope.currency){reset();return;}
      status.textContent=rows.length?'Historical unit prices only. They do not change this budget.':'No materials matched.';
      results.replaceChildren(...rows.map(row=>{
        const li=el('li'),name=el('strong',[row.code,row.description].filter(Boolean).join(' · ')),prices=el('ul');
        const rates=row.rates||[];
        for(const r of rates) prices.append(el('li',r.unit+' · '+r.currency+' · Weighted average: '+r.weighted_average+' · Lowest: '+r.lowest));
        if(!rates.length)prices.append(el('li','No comparable history in this department for the requested unit and currency.'));
        li.append(name,prices);return li;
      }));
    } catch {
      if(id===generation)status.textContent='Could not look up prices for this purchase request and department.';
    } finally {if(id===generation)submit.disabled=false;}
  };
  function searchDescription(value){
    reset();
    input.value=String(value??'').trim().slice(0,120);
    if(input.value.length>=2)timer=setTimeout(()=>form.requestSubmit(),350);
  }
  return {reset,searchDescription};
};
