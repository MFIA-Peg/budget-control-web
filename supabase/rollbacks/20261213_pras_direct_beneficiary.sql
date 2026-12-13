-- Roll back the UI, then run this script to restore legacy registration and the payment picker.
CREATE OR REPLACE FUNCTION public.budget_v2_pras_beneficiaries(p_company_id uuid, p_query text, p_page integer, p_for_draft boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  term text := lower(regexp_replace(btrim(coalesce(p_query,'')), '[[:space:]]+', ' ', 'g'));
  reference_query text := regexp_replace(translate(term,'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789'),
    '^(ben[[:space:]#-]*)?0*','');
begin
  perform pras_private.require_requester();
  if p_company_id is null or not pras_private.requester_scope(p_company_id,null) then raise exception 'Requester access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 or length(term) > 150 or p_for_draft is null then
    raise exception 'Invalid registry search' using errcode = '22023';
  end if;

  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.number desc) from (
      select b.id, b.beneficiary_no as number, 'BEN-' || b.beneficiary_no as reference,
        b.name, b.beneficiary_type, b.status, b.payment_hold, b.document_expiry, b.version,
        case when not p_for_draft and (b.created_by=auth.uid() or pras_private.admin_state()='ready')
          then jsonb_build_object('phone',b.contact_phone,'alternate',b.alternate_phone,'email',b.contact_email) end as contact,
        b.created_by = auth.uid() and b.status in ('draft', 'returned') as editable,
        case when b.created_by=auth.uid() or pras_private.admin_state()='ready' then b.review_note end as review_note,
        b.document_expiry < (now() at time zone 'Asia/Riyadh')::date as expired
      from pras_private.beneficiaries b
      where b.company_id = p_company_id and b.status<>'removed'
        and (pras_private.admin_state()='ready' or b.created_by=auth.uid() or b.status in ('pending_treasury','pending_finance','approved'))
        and (not p_for_draft or (not b.payment_hold and b.status in ('pending_treasury', 'pending_finance', 'approved')
          and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)))
        and (term = '' or strpos(lower(regexp_replace(b.name,'[[:space:]]+',' ','g')),term)>0
          or reference_query=b.beneficiary_no::text)
      order by b.beneficiary_no desc
      limit 26 offset 25 * p_page
    ) q
  ), '[]'::jsonb);
end;
$function$;

grant execute on function public.budget_v2_pras_register_payee(uuid,uuid,text,text,date,jsonb,jsonb,boolean,integer),
  public.budget_v2_pras_save_beneficiary(uuid,integer,uuid,text,text,date),
  public.budget_v2_pras_queue_beneficiary(uuid,integer),
  public.budget_v2_pras_beneficiary_review_queue(uuid,integer),
  public.budget_v2_pras_decide_beneficiary(uuid,integer,text,text),
  public.budget_v2_pras_bank_submit(uuid,uuid,uuid,jsonb)
  to authenticated;

revoke execute on function public.budget_v2_pras_payee_companies(),public.budget_v2_pras_payee_registry(uuid,text,integer),
  public.budget_v2_pras_save_verified_payee(uuid,integer,uuid,text,text,date,jsonb,jsonb),
  public.budget_v2_pras_remove_verified_payee(uuid,uuid,integer),public.budget_v2_pras_verified_payee_details(uuid,uuid),
  public.budget_v2_pras_verified_payee_proof(uuid,uuid) from authenticated;
