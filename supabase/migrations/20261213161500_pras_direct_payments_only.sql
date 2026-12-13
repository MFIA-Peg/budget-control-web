-- Retire third-party requests while keeping existing audit structures available.
alter table pras_private.payment_drafts add constraint pras_direct_payments_only
  check (third_party_original_id is null and third_party_reason is null and third_party_document_id is null)
  not valid;

create or replace function public.budget_v2_pras_save_payment_with_third_party(
  p_id uuid,p_version integer,p_cost_center_id uuid,p_purpose text,p_currency text,p_amount numeric,p_due_date date,
  p_beneficiary_id uuid,p_payment_method text,p_bank_account_id uuid,p_project bigint,p_original uuid,p_reason text)
returns integer language plpgsql security definer set search_path='' as $$
begin
  if p_original is not null or nullif(btrim(p_reason),'') is not null then
    raise exception 'Only direct beneficiary payments are accepted' using errcode='22023';
  end if;
  return public.budget_v2_pras_save_project_payment_draft(p_id,p_version,p_cost_center_id,p_purpose,p_currency,
    p_amount,p_due_date,p_beneficiary_id,p_payment_method,p_bank_account_id,p_project);
end;
$$;

revoke execute on function public.budget_v2_pras_third_party_originals(uuid,text),
  public.budget_v2_pras_submit_third_party_payment(uuid,integer,uuid,uuid,numeric)
  from public,anon,authenticated;
