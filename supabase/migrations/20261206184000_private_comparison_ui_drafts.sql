-- Draft input only. This RPC never modifies a comparison, decision or route.
create table budget_v2.pricing_ui_drafts (
 user_id uuid not null references auth.users(id) on delete cascade,
 draft_key text not null,
 payload jsonb not null,
 updated_at timestamptz not null default now(),
 primary key(user_id,draft_key)
);
alter table budget_v2.pricing_ui_drafts enable row level security;
revoke all on table budget_v2.pricing_ui_drafts from public, anon, authenticated;

create function public.budget_v2_pricing_ui_draft(p_key text,p_action text,p_payload jsonb default null)
returns jsonb language plpgsql security definer set search_path='' as $draft$
declare actor uuid:=auth.uid(); result jsonb;
begin
 if actor is null or not exists (select 1 from budget_v2.members m where m.user_id=actor and m.active) then
  raise exception 'An active workspace account is required' using errcode='42501';
 end if;
 if p_key is null or p_key !~ '^(workflow|legacy|preliminary):[a-z0-9][a-z0-9:_-]{0,159}$' then
  raise exception 'Invalid comparison draft key';
 end if;
 if p_action='read' then
  select d.payload into result from budget_v2.pricing_ui_drafts d
   where d.user_id=actor and d.draft_key=p_key and d.updated_at>now()-interval '30 days';
  return coalesce(result,'{}'::jsonb);
 elsif p_action='delete' or (p_action='save' and p_payload='{}'::jsonb) then
  delete from budget_v2.pricing_ui_drafts d where d.user_id=actor and d.draft_key=p_key;
 elsif p_action='save' then
  if p_payload is null or jsonb_typeof(p_payload)<>'object' or octet_length(p_payload::text)>500000 then
   raise exception 'The comparison draft could not be saved because it is too large or invalid';
  end if;
  delete from budget_v2.pricing_ui_drafts d where d.user_id=actor and d.updated_at<=now()-interval '30 days';
  insert into budget_v2.pricing_ui_drafts(user_id,draft_key,payload)
   values(actor,p_key,p_payload)
   on conflict (user_id,draft_key) do update set payload=excluded.payload,updated_at=now();
  delete from budget_v2.pricing_ui_drafts d where d.user_id=actor and d.draft_key in (
   select old.draft_key from budget_v2.pricing_ui_drafts old where old.user_id=actor
   order by old.updated_at desc,old.draft_key offset 100
  );
 else
  raise exception 'Invalid comparison draft action';
 end if;
 return '{}'::jsonb;
end;
$draft$;
revoke all on function public.budget_v2_pricing_ui_draft(text,text,jsonb) from public, anon;
grant execute on function public.budget_v2_pricing_ui_draft(text,text,jsonb) to authenticated;
