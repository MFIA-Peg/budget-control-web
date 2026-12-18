-- Resync PRAS compatibility views after the native department and bank policy columns.
-- Preserve the existing security barriers and row predicates verbatim.
set local lock_timeout = '5s';

create or replace view central_read.companies with (security_barrier=true) as
 select c.* from pras_private.companies c
 where not central_read.managed('pras')
    or exists(select from central_read.cost_centers cc where cc.company_id=c.id);

create or replace view central_read.payment_drafts with (security_barrier=true) as
 select d.* from pras_private.payment_drafts d
 where central_read.draft_ok(d.id,false);

create or replace view central_read.payment_request_submissions with (security_barrier=true) as
 select s.* from pras_private.payment_request_submissions s
 where central_read.draft_ok(s.draft_id,false);

-- Force the composite-return SQL functions to plan before committing.
do $verify$
begin
 perform 1 from central_read.companies() limit 1;
 perform 1 from central_read.payment_drafts() limit 1;
 perform 1 from central_read.payment_request_submissions() limit 1;
end
$verify$;
