-- Additive PRAS provenance. Historical originals are intentionally not backfilled.
create table pras_private.payment_first_submissions (
  draft_id uuid primary key references pras_private.payment_drafts(id),
  snapshot jsonb not null,
  document_ids uuid[] not null
);
alter table pras_private.payment_first_submissions enable row level security;
revoke all on pras_private.payment_first_submissions from public,anon,authenticated;

create function pras_private.capture_payment_first_submission() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if new.event<>'submitted' or exists(
    select 1 from pras_private.payment_request_events e
    where e.draft_id=new.draft_id and e.event in ('submitted','resubmitted') and e.id<>new.id
  ) then return new; end if;
  insert into pras_private.payment_first_submissions(draft_id,snapshot,document_ids)
  select d.id,jsonb_build_object('reference',s.reference,'submitted_at',new.recorded_at,
    'initiator',m.display_name,'amount',to_jsonb(d)->'amount',
    'currency',coalesce(to_jsonb(d)->'currency',to_jsonb(d)->'currency_code'),
    'beneficiary',b.name,
    'purpose',to_jsonb(d)->'purpose','company_id',s.company_id,'cost_center_id',d.cost_center_id),
    coalesce((select array_agg(a.id order by a.uploaded_at,a.id) from pras_private.payment_documents a
      where a.draft_id=d.id and a.withdrawn_at is null),'{}'::uuid[])
  from pras_private.payment_drafts d join pras_private.payment_request_submissions s on s.draft_id=d.id
  left join pras_private.beneficiaries b on b.id=d.beneficiary_id and b.company_id=s.company_id
  left join budget_v2.members m on m.user_id=new.actor_id where d.id=new.draft_id
  on conflict(draft_id) do nothing;
  return new;
end $$;
revoke all on function pras_private.capture_payment_first_submission() from public,anon,authenticated;
create trigger capture_payment_first_submission after insert on pras_private.payment_request_events
for each row execute function pras_private.capture_payment_first_submission();

create function pras_private.require_payment_provenance_access(p_draft uuid) returns void
language plpgsql stable security definer set search_path='' as $$
begin
  if not pras_private.review_mfa_ok() or not coalesce(pras_private.functional_draft_allowed(p_draft),false)
    or pras_private.payment_document_access(p_draft) is null then
    raise exception 'Payment document unavailable for this session' using errcode='42501';
  end if;
end $$;
revoke all on function pras_private.require_payment_provenance_access(uuid) from public,anon,authenticated;

create function public.budget_v2_pras_payment_provenance(p_draft uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_payment_provenance_access(p_draft);
  return jsonb_build_object('original',(
    select s.snapshot||jsonb_build_object('attachments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'name',d.filename) order by a.ord)
      from unnest(s.document_ids) with ordinality a(id,ord) join pras_private.payment_documents d on d.id=a.id and d.draft_id=s.draft_id),'[]'))
    from pras_private.payment_first_submissions s where s.draft_id=p_draft),
    'events',coalesce((select jsonb_agg(jsonb_build_object('event',e.event,'recorded_at',e.recorded_at,'actor',m.display_name) order by e.id)
      from pras_private.payment_request_events e left join budget_v2.members m on m.user_id=e.actor_id
      where e.draft_id=p_draft),'[]'));
end $$;

create function public.budget_v2_pras_read_original_payment_document(p_draft uuid,p_id uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare payload jsonb;
begin
  perform pras_private.require_payment_provenance_access(p_draft);
  select jsonb_build_object('name',d.filename,'mime',d.mime,'content',encode(d.bytes,'base64')) into payload
  from pras_private.payment_first_submissions s join pras_private.payment_documents d on d.draft_id=s.draft_id
  where s.draft_id=p_draft and d.id=p_id and d.id=any(s.document_ids);
  if payload is null then raise exception 'Original payment document unavailable' using errcode='22023'; end if;
  return payload;
end $$;
revoke all on function public.budget_v2_pras_payment_provenance(uuid),public.budget_v2_pras_read_original_payment_document(uuid,uuid) from public,anon;
grant execute on function public.budget_v2_pras_payment_provenance(uuid),public.budget_v2_pras_read_original_payment_document(uuid,uuid) to authenticated;

