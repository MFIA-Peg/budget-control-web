CREATE OR REPLACE FUNCTION public.budget_v2_primary_portal_assignment_save(p_user uuid, p_portal text, p_version text, p_edits jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare snapshot jsonb; b text; co uuid; dp text;
begin
 perform budget_v2.require_workspace_system_admin();
 if p_portal is null or p_portal not in ('budget','pras') then raise exception 'Invalid assignment portal' using errcode='22023'; end if;
 if p_portal='pras' then perform pras_private.require_functional_admin(); end if;
 perform 1 from budget_v2.members where user_id=p_user and user_id<>auth.uid() and active and not system_admin and removed_at is null for update;
 if not found then raise exception 'Invalid employee' using errcode='42501'; end if;
 snapshot:=public.budget_v2_primary_portal_assignment_read(p_user,p_portal);
 b:=snapshot->>'prefix';
 if b is null or snapshot->'editable' is distinct from 'true'::jsonb then raise exception 'No eligible primary department' using errcode='42501'; end if;
 if p_version is distinct from snapshot->>'version' then raise exception 'Reload changed assignments' using errcode='40001'; end if;
 if jsonb_typeof(p_edits) is distinct from 'array' then raise exception 'Invalid edits' using errcode='22023'; end if;
 if jsonb_array_length(p_edits) not between 1 and 160
  or jsonb_array_length(p_edits)<>(select count(distinct e->>'path') from jsonb_array_elements(p_edits) e)
  or exists(select 1 from jsonb_array_elements(p_edits) e left join pras_private.central_paths p on p.path=e->>'path'
    where p.path is null or jsonb_typeof(e->'checked') is distinct from 'boolean' or not (
     (p.path=b and e->'checked'='true'::jsonb) or (p.depth in (4,5) and starts_with(p.path,b||'/'))))
 then raise exception 'Edit outside this portal or department' using errcode='22023'; end if;
 co:=split_part(b,'/',1)::uuid; dp:=split_part(b,'/',2);
 delete from pras_private.central_nodes n using jsonb_array_elements(p_edits) e
 where n.member=p_user and n.path=e->>'path' and e->'checked'='false'::jsonb;
 if exists(select 1 from jsonb_array_elements(p_edits) e where e->'checked'='true'::jsonb and e->>'path'<>b) then
  insert into pras_private.central_nodes(member,path,changed_by)
  select p_user,p.path,auth.uid() from pras_private.central_paths p
  where p.path in (co::text,co::text||'/'||dp,b) on conflict do nothing;
 end if;
 insert into pras_private.central_nodes(member,path,changed_by)
 select p_user,e->>'path',auth.uid() from jsonb_array_elements(p_edits) e
 where e->'checked'='true'::jsonb and e->>'path'<>b on conflict do nothing;
 if exists(select 1 from pras_private.central_effective e where e.member=p_user and e.company_id=co and e.department_id=dp and e.portal=p_portal
  group by e.company_id,e.department_id,e.portal
  having count(distinct case
   when p_portal='budget' and split_part(e.path,'/',4)='approver' and split_part(e.path,'/',5) in ('approve','return') then 'approve'
   when p_portal='budget' and split_part(e.path,'/',4)='procurement_manager' and split_part(e.path,'/',5) in ('review_second','return') then 'review'
   when split_part(e.path,'/',4) in ('creator','entry','cash','treasury') then 'entry'
   when split_part(e.path,'/',5) in ('review','return') then 'review'
   when split_part(e.path,'/',5)='approve' then 'approve'
   when split_part(e.path,'/',4) in ('issuer','bank') then 'execution'
   when split_part(e.path,'/',4)='accounting' then 'posting' end)>1)
 then raise exception 'Conflicting duties' using errcode='23514'; end if;
 return public.budget_v2_primary_portal_assignment_read(p_user,p_portal);
end
$function$;
