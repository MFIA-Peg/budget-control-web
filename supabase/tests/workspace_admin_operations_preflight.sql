-- Release-only, read-only gate. Run immediately before applying the strict
-- boundary on the target database. Do not insert or amend any accounts here.
-- This is deliberately outside migrations so clean fixtures still install.
do $finance_readiness$
begin
  if not exists(
    select from budget_v2.members m
    where m.active and m.removed_at is null and m.finance_admin and not m.system_admin
  ) then
    raise exception 'Operations cutover blocked: no active Finance-only assignment. No account or role was changed.' using errcode='55006';
  end if;
end;
$finance_readiness$;
select count(*) filter(where m.system_admin and not m.finance_admin) as system_only,
  count(*) filter(where m.finance_admin and not m.system_admin) as finance_only,
  count(*) filter(where m.system_admin and m.finance_admin) as dual_role,
  count(*) filter(where m.finance_admin and not m.system_admin and exists(
    select from pras_private.central_effective e where e.member=m.user_id
      and e.portal='pras' and split_part(e.path,'/',4)='finance' and split_part(e.path,'/',5)='approve'
  )) as finance_only_with_native_pras_approval
from budget_v2.members m where m.active and m.removed_at is null;
