-- Finance-approved vendor contact revisions sync only linked beneficiary contact metadata.
create or replace function workspace_org_private.sync_approved_vendor_contact()
returns trigger language plpgsql security definer set search_path='' as $$
declare b pras_private.beneficiaries%rowtype; v_phone text:=nullif(btrim(new.phone),''); v_email text:=nullif(btrim(new.email),'');
begin
 if old.state=new.state or new.state<>'approved' or new.expected_version<=0 then return new;end if;
 if old.state<>'finance' or new.finance_by is distinct from auth.uid() or new.reviewer_by is null
    or new.created_by in (new.reviewer_by,new.finance_by) or new.reviewer_by=new.finance_by
    or not coalesce(workspace_org_private.vendor_actor(new.company_id,null,'approver','approve'),false) then
  raise exception 'Independent Finance approval is required' using errcode='42501';end if;
 if (v_phone is not null and (v_phone !~ '^[+]?[0-9() .-]{5,30}$' or v_phone !~ '[0-9]'))
  or (v_email is not null and (length(v_email)>254 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$')) then
  raise exception 'Correct the vendor phone or email before Finance approval' using errcode='22023';end if;
 select p.* into b from pras_private.canonical_vendor_beneficiaries l
 join pras_private.beneficiaries p on p.id=l.beneficiary_id and p.company_id=l.company_id
 where l.company_id=new.company_id and l.supplier_id=new.supplier_id for update of p;
 if not found then return new;end if;
 if lower(btrim(b.name))<>lower(btrim(new.vendor_name)) then raise exception 'Vendor and linked payee legal names do not match' using errcode='42501';end if;
 if b.status<>'approved' then return new;end if;
 if (b.contact_phone,b.contact_email) is distinct from (v_phone,v_email) then
  update pras_private.beneficiaries set contact_phone=v_phone,contact_email=v_email,version=version+1,updated_at=clock_timestamp() where id=b.id;
  insert into pras_private.beneficiary_review_events(beneficiary_id,from_status,to_status,actor_id,actor_name,note)
  select b.id,b.status,b.status,m.user_id,m.display_name,'Contact metadata updated from approved canonical vendor revision' from budget_v2.members m where m.user_id=new.finance_by;
 end if;
 return new;
end; $$;
revoke all on function workspace_org_private.sync_approved_vendor_contact() from public,anon,authenticated;
create trigger workspace_vendor_sync_approved_contact after update of state on workspace_org_private.vendor_registration_requests
for each row execute function workspace_org_private.sync_approved_vendor_contact();
