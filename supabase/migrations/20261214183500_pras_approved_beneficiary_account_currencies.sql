CREATE OR REPLACE FUNCTION public.budget_v2_pras_draft_payment_options(p_company_id uuid, p_beneficiary_id uuid, p_currency text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  eligible boolean;
begin
  perform pras_private.require_requester();
  if p_company_id is null or not pras_private.requester_scope(p_company_id,null) then raise exception 'Requester access is required for this company' using errcode='42501'; end if;
  select exists (
    select 1 from pras_private.beneficiaries b where b.id=p_beneficiary_id and b.company_id=p_company_id
      and b.status='approved' and not b.payment_hold and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  ) into eligible;
  return jsonb_build_object(
    'eligible',eligible,
    'account_currencies',case when eligible then coalesce((
      select jsonb_agg(distinct a.currency order by a.currency)
      from pras_private.beneficiary_bank_accounts a
      where a.beneficiary_id=p_beneficiary_id and a.status='approved'
    ),'[]'::jsonb) else '[]'::jsonb end,
    'accounts',case when eligible then coalesce((
      select jsonb_agg(jsonb_build_object('id',a.id,'bank_name',a.bank_name,'last_four',a.last_four) order by a.bank_name,a.last_four,a.id)
      from pras_private.beneficiary_bank_accounts a
      where a.beneficiary_id=p_beneficiary_id and a.status='approved' and a.currency=p_currency
    ),'[]'::jsonb) else '[]'::jsonb end
  );
end;
$function$;
