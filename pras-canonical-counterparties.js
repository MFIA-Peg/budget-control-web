(() => {
  const select=(rows,label)=>[new Option(label,''),...rows.map(row=>new Option(row.reference?row.reference+' · '+row.name:row.name,row.id))];
  let mounted, epoch=0;
  window.PrasCanonicalCounterparties={async configure(rpc){
    if(mounted)return;
    const target=document.querySelector('#payment-budget');
    if(!target)return;
    const current=epoch;
    const comp=await rpc('native_budget_companies',{}).catch(()=>[]);
    if(current!==epoch||!comp.length||mounted)return;
    const root=document.createElement('details');
    root.className='panel pras-panel';
    root.innerHTML='<summary>Link approved shared vendor to an existing payee</summary><form class="pras-form"><label>Company <select name="company" required></select></label><label>Find vendor <input name="vendorQuery" maxlength="150"></label><label>Approved vendor <select name="vendor" required></select></label><label>Find verified payee <input name="beneficiaryQuery" maxlength="150"></label><label>Existing verified payee (exact legal name must match) <select name="beneficiary" required></select></label><button>Link existing payee</button></form><p role="status"></p>';
    target.after(root); mounted=root;
    const form=root.querySelector('form'), els=form.elements, status=root.querySelector('[role=status]');
    let revision=0;
    els.company.replaceChildren(...select(comp,'Choose company'));
    if(comp.length===1)els.company.value=comp[0].id;
    async function fill(){
      const c=els.company.value,n=++revision;
      const oldVendor=els.vendor.value,oldBeneficiary=els.beneficiary.value;
      els.vendor.replaceChildren(...select([],'Select approved vendor'));
      els.beneficiary.replaceChildren(...select([],'Select verified payee'));
      if(!c)return;
      try {
        const [v,b]=await Promise.all([els.vendorQuery,els.beneficiaryQuery].map(field=>rpc('canonical_vendor_binding_choices',{p_company:c,p_query:field.value})));
        if(n!==revision)return;
        els.vendor.replaceChildren(...select(v.vendors,'Select approved vendor'));
        els.beneficiary.replaceChildren(...select(b.beneficiaries,'Select verified payee'));
        if(v.vendors.some(row=>row.id===oldVendor))els.vendor.value=oldVendor;
        if(b.beneficiaries.some(row=>row.id===oldBeneficiary))els.beneficiary.value=oldBeneficiary;
      }catch(e){if(n===revision)status.textContent=e.message;}
    }
    root.ontoggle=()=>{if(root.open)void fill();};
    for(const f of [els.company,els.vendorQuery,els.beneficiaryQuery]) f.onchange=()=>void fill();
    form.onsubmit=async evt=>{
      evt.preventDefault();
      const button=form.querySelector('button');button.disabled=true;
      try {
        await rpc('bind_canonical_vendor',{p_company:els.company.value,p_supplier:els.vendor.value,p_beneficiary:els.beneficiary.value});
        status.textContent='Approved vendor is linked to the existing payee. Bank details were not changed.';
        await fill();
      }catch(e){status.textContent=e.message;}finally{button.disabled=false;}
    };
  },reset(){++epoch;mounted?.remove();mounted=null;}};
})();
