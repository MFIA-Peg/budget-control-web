-- Target mapping is administrative metadata only; no source data is copied.
begin;
create table finance_boq_bridge_private.order_mapping (
 target_order_id bigint primary key,
 target_company_id uuid not null,
 exact_target_erp text not null,
 exact_target_po text not null,
 source_po_id bigint unique not null,
 exact_source_erp text not null,
 exact_source_po text not null,
 source_customer_label text not null,
 review_state text not null default 'pending' check(review_state in ('pending','confirmed','suspended')),
 confirmed_by uuid, confirmed_at timestamptz,
 check(exact_target_erp=exact_source_erp),
 check(lower(btrim(exact_target_po))=lower(btrim(exact_source_po))),
 check((review_state='confirmed' and confirmed_by is not null and confirmed_at is not null) or review_state<>'confirmed')
);
alter table finance_boq_bridge_private.order_mapping enable row level security;
revoke all on finance_boq_bridge_private.order_mapping from public,anon,authenticated,service_role;
create function finance_boq_bridge_private.require_mapping(p_order bigint,p_confirmed boolean default false)
returns finance_boq_bridge_private.order_mapping language plpgsql stable security definer set search_path='' as $$
declare m finance_boq_bridge_private.order_mapping;
begin
 perform budget_v2.require_operations_identity();
 perform project_budget_live.workflow_actor_session();
 select x.* into m from finance_boq_bridge_private.order_mapping x join budget_v2.orders o on o.id=x.target_order_id
 where x.target_order_id=p_order and o.code=x.exact_target_erp and o.order_number=x.exact_target_po and x.target_company_id=workspace_org_private.shared_project_order_company(o.id) and x.review_state<>'suspended'
 and not exists(select 1 from budget_v2.orders o2 where o2.id<>o.id and o2.code=x.exact_target_erp)
 and workspace_org_private.shared_data_finance(x.target_company_id);
 if not found or auth.uid() is null then raise exception 'No authorized exact PO mapping' using errcode='42501';end if;
 if p_confirmed and m.review_state<>'confirmed' then raise exception 'Finance must confirm the exact source mapping first' using errcode='42501';end if;
 return m;
end$$;
create function public.project_budget_boq_source_preview(p_order bigint,p_action text default 'preview',p_source_invoice bigint default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare m finance_boq_bridge_private.order_mapping; r jsonb;
begin
 m:=finance_boq_bridge_private.require_mapping(p_order,false);
 if not coalesce((p_action='preview' and p_source_invoice is null) or (p_action='invoice_list' and (p_source_invoice is null or p_source_invoice>0)) or (p_action='invoice' and p_source_invoice>0) or (p_action='advance' and p_source_invoice is null),false) then raise exception 'Invalid exact source read request';end if;
 r:=finance_boq_bridge_private.fetch_source(p_action,m.source_po_id,p_source_invoice,m.exact_source_erp);
 if r->>'source_order_key' is distinct from ('invoice-system:po:'||m.source_po_id) then raise exception 'Source response identity mismatch';end if;
 if p_action='invoice' and r->>'source_invoice_key' is distinct from ('invoice-system:'||p_source_invoice) then raise exception 'Source invoice response identity mismatch';end if;
 return jsonb_build_object('review_state',m.review_state,'target_order_id',m.target_order_id::text,'target_po',m.exact_target_po,'source_po',m.exact_source_po,'source',r);
end$$;
-- Confirmation persists only the target administrative mapping. No source writes.
create function public.project_budget_boq_confirm_source_mapping(p_order bigint,p_source_po bigint)
returns jsonb language plpgsql security definer set search_path='' as $$
declare m finance_boq_bridge_private.order_mapping; r jsonb;
begin
 m:=finance_boq_bridge_private.require_mapping(p_order,false);
 if p_source_po is distinct from m.source_po_id then raise exception 'Source identity changed';end if;
 -- Recheck exact source identity online before writing a confirmation.
 r:=finance_boq_bridge_private.fetch_source('preview',m.source_po_id,null,m.exact_source_erp);
 if r->>'source_order_key' is distinct from ('invoice-system:po:'||m.source_po_id) or r#>>'{po,po_number}' is distinct from m.exact_source_po or r#>>'{po,erp_code}' is distinct from m.exact_source_erp or r#>>'{po,customer}' is distinct from m.source_customer_label then raise exception 'Source identity changed';end if;
 update finance_boq_bridge_private.order_mapping set review_state='confirmed',confirmed_by=auth.uid(),confirmed_at=clock_timestamp() where target_order_id=p_order and source_po_id=p_source_po and review_state='pending';
 return jsonb_build_object('review_state','confirmed','target_order_id',p_order::text,'source_po_id',p_source_po::text);
end$$;
revoke all on function finance_boq_bridge_private.require_mapping(bigint,boolean) from public,anon,authenticated,service_role;
revoke all on function public.project_budget_boq_source_preview(bigint,text,bigint),public.project_budget_boq_confirm_source_mapping(bigint,bigint) from public,anon,authenticated,service_role;
grant execute on function public.project_budget_boq_source_preview(bigint,text,bigint),public.project_budget_boq_confirm_source_mapping(bigint,bigint) to authenticated;
commit;
