begin;
create function workspace_org_private.vendor_assert_comparison_enrolled(p_comparison bigint) returns void
language plpgsql stable set search_path='' as $$
declare company uuid;
begin
 select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) into company
 from budget_v2.pricing_comparisons c where c.id=p_comparison;
 if company is null or not exists(select from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=p_comparison) or exists(
 select 1 from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=p_comparison and not exists(
  select 1 from workspace_org_private.vendor_company_enrollment e join budget_v2.pricing_suppliers s on s.id=e.supplier_id and s.is_active
  where e.company_id=company and e.supplier_id=cs.supplier_id))
 then raise exception 'All comparison vendors must be approved for the comparison company before workflow or issuance' using errcode='42501';end if;
end $$;
revoke all on function workspace_org_private.vendor_assert_comparison_enrolled(bigint) from public,anon,authenticated;
create function workspace_org_private.vendor_enrollment_lifecycle_guard() returns trigger
language plpgsql security definer set search_path='' as $$
declare cid bigint;
begin
 case TG_TABLE_NAME
 when 'pricing_comparisons' then
  if new.status not in ('submitted','pending_approval','line_workflow','approved') then return null;end if;
  if TG_OP='UPDATE' and old.status is not distinct from new.status then return null;end if;
  cid:=new.id;
 when 'pricing_line_routes' then
  if TG_OP='UPDATE' and old.stage is not distinct from new.stage and old.po_reference is not distinct from new.po_reference then return null;end if;
  -- Returns and cancellation remain available to unwind a historical workflow.
  if new.stage in ('returned','cancelled','creator') and new.po_reference is null then return null;end if;
  cid:=new.comparison_id;
 when 'pricing_preliminary_reviews' then
  if new.state<>'in_review' then return null;end if;
  if TG_OP='UPDATE' and old.state is not distinct from new.state and old.recipient is not distinct from new.recipient then return null;end if;
  cid:=new.comparison_id;
 when 'pricing_review_rounds' then
  if new.po_reference is null and new.issued_at is null then return null;end if;
  if TG_OP='UPDATE' and old.po_reference is not distinct from new.po_reference and old.issued_at is not distinct from new.issued_at then return null;end if;
  cid:=new.comparison_id;
 when 'pricing_quote_discount_issuance' then
  select o.comparison_id into cid from budget_v2.pricing_offers o where o.id=new.offer_id;
 else raise exception 'Unexpected vendor enrollment guard source';
 end case;
 perform workspace_org_private.vendor_assert_comparison_enrolled(cid);
 return null;
end $$;
revoke all on function workspace_org_private.vendor_enrollment_lifecycle_guard() from public,anon,authenticated;
-- Deferred: older SQL inserts a comparison before inserting its participant rows.
create constraint trigger scoped_vendor_comparison after insert or update on budget_v2.pricing_comparisons
 deferrable initially deferred for each row execute function workspace_org_private.vendor_enrollment_lifecycle_guard();
create constraint trigger scoped_vendor_line_route after insert or update on budget_v2.pricing_line_routes
 deferrable initially deferred for each row execute function workspace_org_private.vendor_enrollment_lifecycle_guard();
create constraint trigger scoped_vendor_preliminary after insert or update on budget_v2.pricing_preliminary_reviews
 deferrable initially deferred for each row execute function workspace_org_private.vendor_enrollment_lifecycle_guard();
create constraint trigger scoped_vendor_round_po after insert or update on budget_v2.pricing_review_rounds
 deferrable initially deferred for each row execute function workspace_org_private.vendor_enrollment_lifecycle_guard();
create constraint trigger scoped_vendor_discount_po after insert on budget_v2.pricing_quote_discount_issuance
 deferrable initially deferred for each row execute function workspace_org_private.vendor_enrollment_lifecycle_guard();
commit;
