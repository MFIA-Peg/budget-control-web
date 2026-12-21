begin;
-- The account is registered for requests and Finance approval, but not for bank upload.
alter table pras_private.beneficiary_bank_accounts
 add column registration_proof_pending boolean not null default false;

create function pras_private.assert_bank_upload_ownership_proof(p_draft uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
 if exists(select from pras_private.payment_drafts d
  join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id
  where d.id=p_draft and d.payment_method='bank_transfer' and a.registration_proof_pending
 ) then raise exception 'Attach the beneficiary bank ownership certificate before uploading this payment to the bank' using errcode='22023';end if;
end $$;
revoke all on function pras_private.assert_bank_upload_ownership_proof(uuid) from public,anon,authenticated;

create function pras_private.guard_registered_bank_upload()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if (new.treasury_handoff_at is not null and new.treasury_handoff_at is distinct from old.treasury_handoff_at)
 or (new.bank_confirmed_at is not null and new.bank_confirmed_at is distinct from old.bank_confirmed_at)
 or (new.bank_operation is not null and new.bank_operation is distinct from old.bank_operation) then
   perform pras_private.assert_bank_upload_ownership_proof(new.draft_id);
 end if;
 return new;
end $$;
revoke all on function pras_private.guard_registered_bank_upload() from public,anon,authenticated;
create trigger pras_registration_proof_upload before update of treasury_handoff_at,bank_confirmed_at,bank_operation
 on pras_private.payment_request_submissions for each row execute function pras_private.guard_registered_bank_upload();

create function pras_private.guard_registered_bank_execution()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 perform pras_private.assert_bank_upload_ownership_proof(new.draft_id);
 return new;
end $$;
revoke all on function pras_private.guard_registered_bank_execution() from public,anon,authenticated;
create trigger pras_registration_proof_execution before insert or update on pras_private.payment_executions
 for each row execute function pras_private.guard_registered_bank_execution();

-- The original payment creator completes the missing bank certificate.
-- Bank staff get a redacted beneficiary-name-only queue card.
create function public.budget_v2_pras_registration_proof_status(p_company uuid,p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if not exists(select from pras_private.payment_drafts d where d.id=p_id and d.created_by=auth.uid() and d.native_company_id=p_company
   and (pras_private.may_file_department_payment(p_company,d.origin_department_id,d.charged_department_id,d.project_id,'edit') or pras_private.may_file_department_payment(p_company,d.origin_department_id,d.charged_department_id,d.project_id,'add')))
 then raise exception 'Only the assigned payment creator can complete this beneficiary registration' using errcode='42501';end if;
 select jsonb_build_object('required',coalesce(a.registration_proof_pending,false),'bank_name',a.bank_name,'last_four',a.last_four)
 into result from pras_private.payment_drafts d
 join pras_private.payment_request_submissions s on s.draft_id=d.id and s.company_id=p_company
 left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id
 where d.id=p_id and d.payment_method='bank_transfer' and s.status in ('pending_manager','pending_finance','pending_treasury','approved') and s.treasury_handoff_at is null;
 if result is null then raise exception 'This payment is not awaiting bank upload' using errcode='42501';end if;
 return result;
end $$;
revoke all on function public.budget_v2_pras_registration_proof_status(uuid,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_registration_proof_status(uuid,uuid) to authenticated;

create function public.budget_v2_pras_attach_registration_proof(p_company uuid,p_id uuid,p_version integer,p_name text,p_mime text,p_base64 text,p_bank_name text)
returns void language plpgsql security definer set search_path='' as $$
declare acct pras_private.beneficiary_bank_accounts; bytes bytea; fname text:=btrim(p_name);bank text:=nullif(btrim(p_bank_name),'');
begin
 perform budget_v2.require_operations_identity();
 if not exists(select from pras_private.payment_drafts d where d.id=p_id and d.created_by=auth.uid() and d.native_company_id=p_company
   and (pras_private.may_file_department_payment(p_company,d.origin_department_id,d.charged_department_id,d.project_id,'edit') or pras_private.may_file_department_payment(p_company,d.origin_department_id,d.charged_department_id,d.project_id,'add')))
 then raise exception 'Only the assigned payment creator can complete this beneficiary registration' using errcode='42501';end if;
 select a.* into acct from pras_private.payment_drafts d join pras_private.payment_request_submissions s on s.draft_id=d.id
 join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id and a.beneficiary_id=d.beneficiary_id
 where d.id=p_id and d.version=p_version and d.payment_method='bank_transfer'
 and s.company_id=p_company and s.status in ('pending_manager','pending_finance','pending_treasury','approved') and s.treasury_handoff_at is null
 and a.status='approved' and a.registration_proof_pending for update of d,a;
 if not found then raise exception 'This payment or bank account changed. Refresh the queue.' using errcode='42501';end if;
 if fname is null or length(fname) not between 1 and 180 or fname ~ '[[:cntrl:]/\\]' then raise exception 'Attach an official bank certificate' using errcode='22023';end if;
 if length(bank)>150 then raise exception 'Enter a valid bank name' using errcode='22023';end if;
 if nullif(btrim(acct.bank_name),'') is not null and bank is not null and lower(btrim(acct.bank_name))<>lower(bank)
 then raise exception 'The bank name does not match the registered account. Correct the account separately.' using errcode='22023';end if;
 bytes:=pras_private.payment_execution_proof(p_base64,p_mime);
 if bytes is null or octet_length(bytes)=0 then raise exception 'Attach an official bank certificate' using errcode='22023';end if;
 insert into pras_private.verified_payee_proofs(bank_id,filename,mime,content) values(acct.id,fname,p_mime,bytes);
 update pras_private.beneficiary_bank_accounts set registration_proof_pending=false,bank_name=coalesce(bank,acct.bank_name),
 version=version+1,updated_at=clock_timestamp() where id=acct.id;
 perform pras_private.bank_event(acct.id,'approved_with_attachment');
end $$;
revoke all on function public.budget_v2_pras_attach_registration_proof(uuid,uuid,integer,text,text,text,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_attach_registration_proof(uuid,uuid,integer,text,text,text,text) to authenticated;
-- Redact at the data boundary, rather than simply hiding the amounts in the UI.
do $patch$
declare f text;old text;replacement text;
begin
 f:=pg_get_functiondef(coalesce(to_regprocedure('workspace_operations_impl.budget_v2_pras_payment_execution_stage_queue(uuid,integer,text)'),'public.budget_v2_pras_payment_execution_stage_queue(uuid,integer,text)'::regprocedure));
 old:='jsonb_agg(to_jsonb(q) order by q.paid,q.submitted_at,q.id)';
 replacement:='jsonb_agg(case when q.registration_proof_pending then jsonb_build_object(''beneficiary'',q.beneficiary,''registration_proof_pending'',true) else to_jsonb(q) end order by q.paid,q.submitted_at,q.id)';
 if strpos(f,old)=0 then raise exception 'Unexpected bank upload queue definition';end if;
 f:=replace(f,old,replacement);
 old:='b.name as beneficiary,a.label as funding_account';
 replacement:='b.name as beneficiary,coalesce(bank.registration_proof_pending,false) and d.payment_method=''bank_transfer'' as registration_proof_pending,a.label as funding_account';
 if strpos(f,old)=0 then raise exception 'Unexpected bank beneficiary projection';end if;
 execute replace(f,old,replacement);
 f:=pg_get_functiondef('pras_private.payment_document_access(uuid)'::regprocedure);
 old:='and pras_private.native_payment_role(d,''bank'',array[''upload'',''proof'']) then ''view''';
 replacement:='and pras_private.native_payment_role(d,''bank'',array[''upload'',''proof'']) and not exists(select from pras_private.beneficiary_bank_accounts ba where ba.id=d.bank_account_id and ba.registration_proof_pending) then ''view''';
 if strpos(f,old)=0 then raise exception 'Unexpected bank document access definition';end if;
 f:=replace(f,old,replacement);
 old:='(r.role_code=''treasury'' and s.status in (''pending_treasury'',''pending_executive'',''pending_executive_second'',''approved'',''paid''))';
 replacement:='(r.role_code=''treasury'' and s.status in (''pending_treasury'',''pending_executive'',''pending_executive_second'',''approved'',''paid'') and not exists(select from pras_private.beneficiary_bank_accounts ba where ba.id=d.bank_account_id and ba.registration_proof_pending))';
 if strpos(f,old)=0 then raise exception 'Unexpected legacy bank document access definition';end if;
 execute replace(f,old,replacement);
 f:=pg_get_functiondef(coalesce(to_regprocedure('workspace_operations_impl.budget_v2_pras_native_bank_workspace(integer,text)'),'public.budget_v2_pras_native_bank_workspace(integer,text)'::regprocedure));
 old:='a.last_four as payment_bank_last_four,d.payment_method';
 replacement:='a.last_four as payment_bank_last_four,coalesce(a.registration_proof_pending,false) as registration_proof_pending,d.payment_method';
 if strpos(f,old)=0 then raise exception 'Unexpected creator payment projection';end if;
 execute replace(f,old,replacement);
 f:=pg_get_functiondef(coalesce(to_regprocedure('workspace_operations_impl.budget_v2_pras_payment_finance_queue(uuid,integer)'),'public.budget_v2_pras_payment_finance_queue(uuid,integer)'::regprocedure));
 old:='b.name as beneficiary,a.bank_name,a.last_four';
 replacement:='b.name as beneficiary,a.bank_name,a.last_four,coalesce(a.registration_proof_pending,false) as registration_proof_pending';
 if strpos(f,old)=0 then raise exception 'Unexpected Finance payment projection';end if;
 execute replace(f,old,replacement);
 f:=pg_get_functiondef(coalesce(to_regprocedure('workspace_operations_impl.budget_v2_pras_native_draft_payment_options(uuid,bigint,text,uuid,text)'),'public.budget_v2_pras_native_draft_payment_options(uuid,bigint,text,uuid,text)'::regprocedure));
 old:=$old$'id',a.id,'bank_name',a.bank_name,'last_four',a.last_four$old$;
 replacement:=old||$new$,'registration_proof_pending',a.registration_proof_pending$new$;
 if strpos(f,old)=0 then raise exception 'Unexpected creator bank account options';end if;
 execute replace(f,old,replacement);
end $patch$;
commit;
