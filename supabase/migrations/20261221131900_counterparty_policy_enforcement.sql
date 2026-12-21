begin;
-- Once the new registry UI has been deployed, do not allow old clients to bypass
-- the classified intake rules through the legacy unclassified creation RPC.
revoke all on function public.budget_v2_pras_save_verified_payee(uuid,integer,uuid,text,text,date,jsonb,jsonb) from public,anon,authenticated;
do $patch$
declare f text;anchor text:='-- Serialize retries and require identical data; do not replace snapshots.';
begin
 f:=pg_get_functiondef('public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb,text,text,text,text,jsonb)'::regprocedure);
 if strpos(f,anchor)=0 then raise exception 'Unexpected supplier registration entry point';end if;
 execute replace(f,anchor,anchor||$new$
 if not coalesce(p_documents?'policy',false) then raise exception 'Choose the supplier registration type; reload the updated Vendor Registry' using errcode='22023';end if;$new$);
end $patch$;
create function pras_private.require_classified_local_bank_identifiers()
returns trigger language plpgsql set search_path='' as $$
declare kind text;
begin
 select b.registration_policy->>'kind' into kind from pras_private.beneficiaries b where b.id=new.beneficiary_id;
 if kind in ('local_company','local_individual') and (new.country<>'SA' or new.account_kind<>'iban' or new.account_number_secret_id is null)
 then raise exception 'Both the Saudi IBAN and the account number are required' using errcode='22023';end if;
 return new;
end $$;
revoke all on function pras_private.require_classified_local_bank_identifiers() from public,anon,authenticated;
create trigger classified_local_bank_identifiers before insert or update of country,account_kind,account_number_secret_id on pras_private.beneficiary_bank_accounts
 for each row execute function pras_private.require_classified_local_bank_identifiers();
commit;
