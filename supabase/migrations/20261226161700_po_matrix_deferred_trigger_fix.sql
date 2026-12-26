begin;
-- Constraint trigger runs at transaction end after the public SECURITY DEFINER
-- RPC returns, so it must perform the internal read using its owner, not the
-- authenticated caller. It remains non-callable and has an empty search path.
alter function budget_boq_private.guard_po_matrix_existing_work() security definer;
revoke all on function budget_boq_private.guard_po_matrix_existing_work() from public,anon,authenticated,service_role;
commit;
