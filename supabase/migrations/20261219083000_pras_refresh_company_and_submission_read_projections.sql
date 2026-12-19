-- Keep typed PRAS read views aligned with the executive policy field.
create or replace view central_read.companies as SELECT id,
    code,
    name,
    created_at,
    executive_approval_enabled,
    bank_account_limit,
    cash_box_limit,
    treasury_limits_version,
    fx_rate_tolerance_pct,
    fx_fee_tolerance_sar,
    fx_policy_version,
    single_external_bank_executive,
    portal_executive_required
   FROM pras_private.companies c
  WHERE NOT central_read.managed('pras'::text) OR (EXISTS ( SELECT
           FROM central_read.cost_centers cc
          WHERE cc.company_id = c.id));;

do $verify$
begin
 if (select array_agg(a.attname::text||':'||a.atttypid::text order by a.attnum)
    from pg_attribute a where a.attrelid='central_read.companies'::regclass and a.attnum>0 and not a.attisdropped)
   is distinct from
   (select array_agg(a.attname::text||':'||a.atttypid::text order by a.attnum)
    from pg_attribute a where a.attrelid='pras_private.companies'::regclass and a.attnum>0 and not a.attisdropped) then
    raise exception 'Company projection still does not match the returned row type';
 end if;
 perform 1 from central_read.companies() limit 1;
end
$verify$;

create or replace view central_read.payment_request_submissions as SELECT draft_id,
    company_id,
    reference,
    budget_id,
    reserved_sar,
    status,
    submitted_at,
    review_note,
    finance_by,
    submitted_from_version,
    treasury_account_id,
    funding_selected_by,
    movement_type,
    covered_liquidity_sar,
    treasury_by,
    executive_first_by,
    executive_second_by,
    executive_approval_required,
    fx_quote_id,
    fx_estimated_fee,
    fx_total_sar,
    fx_rate_tol,
    fx_fee_tol,
    scheduled_payment_on,
    treasury_handoff_reference,
    treasury_handoff_by,
    treasury_handoff_at,
    bank_confirmed_by,
    bank_confirmed_at,
    manager_id,
    manager_approved_at,
    bank_operation,
    bank_beneficiary_name,
    bank_operator_id,
    single_external_bank_executive,
    native_request,
    portal_executive_required
   FROM pras_private.payment_request_submissions s
  WHERE central_read.draft_ok(draft_id, false);;
do $verify$ begin
 if (select array_agg(a.attname::text||':'||a.atttypid::text order by a.attnum)
 from pg_attribute a where a.attrelid='central_read.payment_request_submissions'::regclass and a.attnum>0 and not a.attisdropped)
 is distinct from (select array_agg(a.attname::text||':'||a.atttypid::text order by a.attnum)
 from pg_attribute a where a.attrelid='pras_private.payment_request_submissions'::regclass and a.attnum>0 and not a.attisdropped) then
 raise exception 'Submission projection does not match returned row type';end if;
 perform 1 from central_read.payment_request_submissions() limit 1;
end $verify$;
