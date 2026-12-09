-- Delete one comparison's operational records only. Never reverse accounting,
-- alter catalog/master data or cancel a PO outside Supplier Pricing.
-- Lock the comparison before checking and removing dependent workflow records.
-- Requests for binary cleanup survive a failed browser request and contain
-- no report contents, PO references or comparison number. Finance can resume.
create table budget_v2.pricing_quote_purge_queue (
 comparison_id bigint not null,
 path text primary key,
 check (path like comparison_id::text || '/%')
);
alter table budget_v2.pricing_quote_purge_queue enable row level security;
revoke all on table budget_v2.pricing_quote_purge_queue from public,anon,authenticated;
create index pricing_quote_purge_queue_comparison_idx on budget_v2.pricing_quote_purge_queue(comparison_id);

create function budget_v2.pricing_can_clean_quote_path(p_path text)
returns boolean language sql stable security definer set search_path='' as $policy$
 select coalesce(budget_v2.pricing_finance_may_act_in_role(auth.uid()),false)
    and exists(select 1 from budget_v2.pricing_quote_purge_queue q where q.path=p_path)
$policy$;
revoke all on function budget_v2.pricing_can_clean_quote_path(text) from public,anon,authenticated;
grant execute on function budget_v2.pricing_can_clean_quote_path(text) to authenticated;
create policy "pricing_finance_purge_select" on storage.objects for select to authenticated
 using(bucket_id='supplier-pricing-quotes' and budget_v2.pricing_can_clean_quote_path(name));
create policy "pricing_finance_purge_delete" on storage.objects for delete to authenticated
 using(bucket_id='supplier-pricing-quotes' and budget_v2.pricing_can_clean_quote_path(name));

-- Serialize quote uploads/renames with the comparison row's purge lock.
create function budget_v2.pricing_quote_container_is_live(p_path text)
returns boolean language plpgsql security definer set search_path='' as $container$
declare folder text:=split_part(p_path,'/',1);
begin
 if auth.uid() is null or folder !~ '^[1-9][0-9]{0,18}$'
 or (length(folder)=19 and folder collate "C">'9223372036854775807') then return false; end if;
 perform 1 from budget_v2.pricing_comparisons where id=folder::bigint for key share;
 return found;
end
$container$;
revoke all on function budget_v2.pricing_quote_container_is_live(text) from public,anon,authenticated;
grant execute on function budget_v2.pricing_quote_container_is_live(text) to authenticated;
create policy "pricing_quote_live_upload" on storage.objects as restrictive for insert to authenticated
 with check(bucket_id<>'supplier-pricing-quotes' or budget_v2.pricing_quote_container_is_live(name));
create policy "pricing_quote_live_move" on storage.objects as restrictive for update to authenticated
 using(bucket_id<>'supplier-pricing-quotes' or budget_v2.pricing_quote_container_is_live(name))
 with check(bucket_id<>'supplier-pricing-quotes' or budget_v2.pricing_quote_container_is_live(name));

-- Only permit new references within their owning comparison. Existing
-- malformed or shared references are not assumed safe for automatic purge.
create function budget_v2.pricing_quote_reference_matches_container()
returns trigger language plpgsql set search_path='' as $ref$
begin
 if (nullif(btrim(new.quote_file_path),'') is not null and new.quote_file_path not like new.comparison_id::text||'/%')
 or (nullif(btrim(new.quote_attachment_path),'') is not null and new.quote_attachment_path not like new.comparison_id::text||'/%') then
  raise exception 'Supplier quote files must belong to the same comparison.';
 end if;
 return new;
end
$ref$;
revoke all on function budget_v2.pricing_quote_reference_matches_container() from public,anon,authenticated;
create trigger pricing_quote_reference_matches_container
 before insert or update of comparison_id,quote_file_path,quote_attachment_path
 on budget_v2.pricing_comparison_suppliers for each row execute function budget_v2.pricing_quote_reference_matches_container();

-- Reject re-creation of per-comparison UI drafts from a tab that was
-- open during deletion. The existing queue-wide draft remains unaffected.
create function budget_v2.pricing_live_comparison_ui_draft()
returns trigger language plpgsql security definer set search_path='' as $draft$
declare folder text:=split_part(new.draft_key,':',2);
begin
 if split_part(new.draft_key,':',1) not in ('preliminary','legacy','workflow','project-review')
 or folder !~ '^[1-9][0-9]{0,18}$' then return new; end if;
 if length(folder)=19 and folder collate "C">'9223372036854775807' then
  raise exception 'Comparison not found.';
 end if;
 perform 1 from budget_v2.pricing_comparisons where id=folder::bigint for key share;
 if not found then raise exception 'Comparison not found.'; end if;
 return new;
end
$draft$;
revoke all on function budget_v2.pricing_live_comparison_ui_draft() from public,anon,authenticated;
create trigger pricing_live_comparison_ui_draft
 before insert or update of draft_key on budget_v2.pricing_ui_drafts
 for each row execute function budget_v2.pricing_live_comparison_ui_draft();

create function public.budget_v2_pricing_pending_quote_cleanup(p_comparison_id bigint default null)
returns jsonb language plpgsql stable security definer set search_path='' as $pending$
begin
 if not coalesce(budget_v2.pricing_finance_may_act_in_role(auth.uid()),false) then
  raise exception 'Only the Finance Manager can clean deleted comparison files.' using errcode='42501';
 end if;
 return (select jsonb_build_object('paths',coalesce(jsonb_agg(q.path order by q.path),'[]'::jsonb))
  from (select path from budget_v2.pricing_quote_purge_queue
        where p_comparison_id is null or comparison_id=p_comparison_id order by path limit 500) q);
end
$pending$;
revoke all on function public.budget_v2_pricing_pending_quote_cleanup(bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_pending_quote_cleanup(bigint) to authenticated;

create function public.budget_v2_pricing_finish_quote_cleanup(p_comparison_id bigint default null)
returns bigint language plpgsql security definer set search_path='' as $finish$
begin
 if not coalesce(budget_v2.pricing_finance_may_act_in_role(auth.uid()),false) then
  raise exception 'Only the Finance Manager can clean deleted comparison files.' using errcode='42501';
 end if;
 -- Verify no live storage object remains. No SQL deletes storage metadata.
 delete from budget_v2.pricing_quote_purge_queue q
 where (p_comparison_id is null or q.comparison_id=p_comparison_id)
 and not exists(select 1 from storage.objects o where o.bucket_id='supplier-pricing-quotes' and o.name=q.path);
 return (select count(*) from budget_v2.pricing_quote_purge_queue where p_comparison_id is null or comparison_id=p_comparison_id);
end
$finish$;
revoke all on function public.budget_v2_pricing_finish_quote_cleanup(bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_finish_quote_cleanup(bigint) to authenticated;

create function public.budget_v2_pricing_finance_delete_access()
returns boolean language sql stable security definer set search_path='' as $access$
 select coalesce(budget_v2.pricing_finance_may_act_in_role(auth.uid()),false)
$access$;
revoke all on function public.budget_v2_pricing_finance_delete_access() from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_finance_delete_access() to authenticated;

create function public.budget_v2_pricing_finance_delete_comparison(
 p_comparison_id bigint, p_comparison_no text
) returns jsonb language plpgsql security definer set search_path='' as $purge$
declare
 c budget_v2.pricing_comparisons%rowtype;
 queued_count integer;
begin
 if not coalesce(budget_v2.pricing_finance_may_act_in_role(auth.uid()),false) then
  raise exception 'Only the Finance Manager can permanently delete a comparison.' using errcode='42501';
 end if;
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if not found then raise exception 'Comparison not found.'; end if;
 if p_comparison_no is distinct from c.comparison_no or p_comparison_no is null then
  raise exception 'Enter the exact comparison number to confirm deletion.';
 end if;

 -- A ledger line may outlive a removed link; check its original exact
 -- reference and posting type too. Estimated links can be aggregated into
 -- a budget revision; never assume a NULL linked_cost_id means safe.
 if exists(select 1 from budget_v2.pricing_budget_links where comparison_id=c.id)
 or exists(select 1 from budget_v2.costs where reference=c.comparison_no
             and transaction_type='Supplier Pricing Award') then
  raise exception 'Deletion blocked: resolve the linked budget entry and clear its pricing link first.';
 end if;
 if exists(select 1 from training_demo.batch where seed_comparison=c.id) then
  raise exception 'Delete this comparison through Training Demo management instead.';
 end if;

 -- Queue only exact objects in this comparison's folder; don't guess at
 -- old references outside that folder or remove a file another comparison uses.
 if exists(select 1 from budget_v2.pricing_comparison_suppliers sp where comparison_id=c.id and
           ((nullif(btrim(quote_file_path),'') is not null and quote_file_path not like c.id::text||'/%')
            or (nullif(btrim(quote_attachment_path),'') is not null and quote_attachment_path not like c.id::text||'/%')))
 or exists(select 1 from budget_v2.pricing_comparison_suppliers sp where comparison_id<>c.id
         and (quote_file_path like c.id::text||'/%' or quote_attachment_path like c.id::text||'/%')) then
  raise exception 'Deletion blocked: a supplier quote file reference is shared or outside this comparison.';
 end if;
 insert into budget_v2.pricing_quote_purge_queue(comparison_id,path)
 select c.id, name from storage.objects
 where bucket_id='supplier-pricing-quotes' and name like c.id::text||'/%';
 get diagnostics queued_count=row_count;

 delete from budget_v2.pricing_ui_drafts
  where split_part(draft_key,':',1) in ('preliminary','legacy','workflow','project-review')
  and split_part(draft_key,':',2)=c.id::text;
 delete from budget_v2.pricing_audit_log where entity_type='comparison' and entity_id=c.id;
 delete from budget_v2.pricing_creator_revision_cover_events e using budget_v2.pricing_creator_revision_cover k
  where e.cover_id=k.id and k.comparison_id=c.id;
 delete from budget_v2.pricing_creator_revision_cover where comparison_id=c.id;
 delete from budget_v2.pricing_preliminary_review_takeovers where comparison_id=c.id;
 delete from budget_v2.pricing_finance_line_overrides where comparison_id=c.id;
 delete from budget_v2.pricing_line_takeovers where comparison_id=c.id;
 delete from budget_v2.pricing_finance_role_context where comparison_id=c.id;
 delete from budget_v2.pricing_finance_created_comparisons where comparison_id=c.id;
 delete from budget_v2.pricing_line_route_events e using budget_v2.pricing_line_routes r
  where e.item_id=r.item_id and r.comparison_id=c.id;
 delete from budget_v2.pricing_line_routes where comparison_id=c.id;
 delete from budget_v2.pricing_comparison_revisions where comparison_id=c.id;
 delete from budget_v2.pricing_awards where comparison_id=c.id;
 -- The ordinary preliminary-delete trigger checks these lock rows.
 delete from budget_v2.pricing_preliminary_reviews where comparison_id=c.id;
 -- Cascades clear item offers, issuance discount snapshots, supplier
 -- snapshots, import batches, legacy review rounds, and supplier terms.
 delete from budget_v2.pricing_comparisons where id=c.id;
 return jsonb_build_object('deleted',true,'pending_files',queued_count);
end
$purge$;
revoke all on function public.budget_v2_pricing_finance_delete_comparison(bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_finance_delete_comparison(bigint,text) to authenticated;

-- Do not leave the prior draft/returned endpoint available to bypass the
-- CFO role, exact comparison confirmation or dependency checks.
revoke all on function public.budget_v2_pricing_delete_comparison(bigint) from public,anon,authenticated;
notify pgrst,'reload schema';
