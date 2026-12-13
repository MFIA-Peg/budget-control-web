-- Restore the previous frontend before running this rollback.
alter table pras_private.payment_drafts drop constraint pras_direct_payments_only;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_save_payment_with_third_party(p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text, p_currency text, p_amount numeric, p_due_date date, p_beneficiary_id uuid, p_payment_method text, p_bank_account_id uuid, p_project bigint, p_original uuid, p_reason text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare saved integer; reason text:=nullif(btrim(p_reason),''); current_draft pras_private.payment_drafts;
begin
  perform pras_private.require_requester();
  if not pras_private.requester_center(p_cost_center_id) then raise exception 'Requester access is required for this cost center' using errcode='42501'; end if;
  if p_original is not null and (p_original=p_beneficiary_id or coalesce(length(reason),0) not between 1 and 500
    or not exists(select 1 from pras_private.beneficiaries b join pras_private.cost_centers c on c.id=p_cost_center_id and c.company_id=b.company_id
      where b.id=p_original and b.status='approved' and not b.payment_hold
        and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date))) then
    raise exception 'Select a different approved original beneficiary and provide a reason for paying the third party' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('pras_draft_project:'||p_id::text,0));
  select * into current_draft from pras_private.payment_drafts where id=p_id and created_by=auth.uid() for update;
  if found and p_version is null and (current_draft.third_party_original_id,current_draft.third_party_reason)
    is distinct from (p_original,case when p_original is not null then reason end) then
    raise exception 'The draft already exists with different third-party details. Reopen it.' using errcode='22023';
  end if;
  if current_draft.id is not null and current_draft.version=p_version and p_original is distinct from current_draft.third_party_original_id then
    if exists(select 1 from pras_private.payment_request_submissions where draft_id=p_id and status not in ('returned','withdrawn')) then
      raise exception 'Only editable drafts can change the original beneficiary' using errcode='22023';
    end if;
    update pras_private.payment_drafts set third_party_original_id=null,third_party_reason=null,third_party_document_id=null where id=p_id;
  end if;
  saved:=public.budget_v2_pras_save_project_payment_draft(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,p_payment_method,p_bank_account_id,p_project);
  update pras_private.payment_drafts set third_party_original_id=p_original,
    third_party_reason=case when p_original is not null then reason end,third_party_document_id=null
    where id=p_id and created_by=auth.uid() and version=saved;
  return saved;
end;
$function$;

grant execute on function public.budget_v2_pras_third_party_originals(uuid,text),public.budget_v2_pras_submit_third_party_payment(uuid,integer,uuid,uuid,numeric) to authenticated;
