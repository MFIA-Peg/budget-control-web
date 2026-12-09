(() => {
 const when=new Intl.DateTimeFormat('en-GB',{day:'2-digit',month:'short',year:'numeric',hour:'2-digit',minute:'2-digit',hourCycle:'h23',timeZone:'Asia/Riyadh'});
 const stages={project:'Project Manager Review',purchasing:'Purchasing Review',finance:'Finance Approval',issue:'Vendor PO Issuance',creator:'Creator',completed:'Completed',cancelled:'Cancelled'};
 const labels={
  sent:'Sent for review',accept:'Accepted',accepted:'Accepted',reject:'Rejected',rejected:'Rejected',
  technical_specification_selected:'Confirmed specification; other options excluded',technical_alternative_confirmed:'Confirmed technical alternative',technical_alternative_rejected:'Rejected technical alternative',cancel:'Cancelled item',return:'Returned for changes',returned:'Returned for changes',resubmit:'Revised and resubmitted',
  issue:'Recorded Vendor PO issuance',issued:'Recorded Vendor PO issuance',approved:'Approved',submitted:'Submitted for review',
  created:'Updated comparison details or offers',finance_created_on_behalf:'Created comparison on behalf',finance_creator_sent_on_behalf:'Sent comparison on behalf',pricing_creator_closed_rejected:'Closed as rejected',
  preliminary_review_send:'Sent for preliminary review',preliminary_review_approve:'Approved preliminary pricing',
  preliminary_review_return:'Returned preliminary pricing for changes',preliminary_review_withdraw:'Withdrew from preliminary review',
  preliminary_review_link:'Linked to a Client Purchase Request',preliminary_linked_to_customer_po:'Linked to a Client Purchase Request',
  preliminary_review_budget:'Linked as a budget pricing reference',preliminary_review_archive:'Archived as historical pricing',
  preliminary_review_reopen:'Reopened historical pricing for linking'
 };
 function el(tag,value){const n=document.createElement(tag);if(value!=null)n.textContent=value;return n;}
 function activity(id,load){
  const details=el('details'),status=el('p'),list=el('ol'),older=el('button','Show older activity');
  details.className='comparison-activity';details.style.marginBlock='.5rem';
  details.append(el('summary','Comparison Activity'),status,list,older);
  status.setAttribute('role','status');
  list.style.paddingInlineStart='1.25rem';older.type='button';older.hidden=true;
  let offset=0,pending=false,started=false;
  async function next(){
   if(pending)return;
   pending=true;older.disabled=true;status.textContent='Loading activity…';
   try{
    const data=await load({p_comparison_id:id,p_offset:offset});
    for(const e of data.events||[]){
     const at=new Date(e.at),parts=[e.actor,labels[e.action]||String(e.action||'').replaceAll('_',' ')];
     if(e.role_owner)parts.push('On behalf of '+e.role_owner+(e.acting_role?' ('+(stages[e.acting_role]||e.acting_role)+')':''));
     if(e.line!=null)parts.push('Line '+e.line);
     if(e.specification_changed)parts.push('Specification changed');
     if(e.price_edits>0)parts.push(e.price_edits+' offer price'+(e.price_edits===1?' changed':'s changed'));
     if(e.to_stage&&e.to_stage!==e.from_stage)parts.push(stages[e.to_stage]||e.to_stage);
     if(e.recipient)parts.push('Sent to '+e.recipient);
     const item=el('li',parts.filter(Boolean).join(' · '));
     if(Number.isFinite(at.valueOf())){
      const t=el('time',when.format(at)+' AST');t.dateTime=at.toISOString();t.style.display='block';
      item.append(t);
     }
     list.append(item);
    }
    offset+=(data.events||[]).length;
    status.textContent=offset?'':'No recorded actions after submission.';
    older.hidden=!data.has_more;older.textContent='Show older activity';started=true;
   }catch(err){
    status.textContent=err.message||'Could not load comparison activity.';
    older.hidden=false;older.textContent='Retry';
   }finally{pending=false;older.disabled=false;}
  }
  details.addEventListener('toggle',()=>{if(details.open&&!started)next();});
  older.onclick=next;
  return details;
 }
 window.PricingComparisonActivity={activity};
})();
