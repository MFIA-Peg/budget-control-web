create table pras_private.payment_notification_reads (
  user_id uuid not null references auth.users(id) on delete cascade,
  event_id bigint not null references pras_private.payment_request_events(id) on delete cascade,
  primary key (user_id,event_id)
);
alter table pras_private.payment_notification_reads enable row level security;
revoke all on table pras_private.payment_notification_reads from public,anon,authenticated;

create function pras_private.payment_notification_title(p_event text)
returns text
language sql immutable
set search_path = ''
as $$
  select case p_event
    when 'funding_selected' then 'Finance approved and selected funding'
    when 'approved' then 'Finance approved the request'
    when 'returned' then 'Finance returned the request for correction'
    when 'treasury_allocated' then 'Treasury allocated the payment'
    when 'treasury_returned' then 'Treasury returned the request for correction'
    when 'executive_first_approved' then 'Executive approver 1 approved the request'
    when 'executive_second_approved' then 'Executive approver 2 approved the request'
    when 'executive_first_returned' then 'Executive approver 1 returned the request'
    when 'executive_second_returned' then 'Executive approver 2 returned the request'
    when 'payment_returned_for_reapproval' then 'Payment returned to Finance for reapproval'
    when 'payment_recorded' then 'Payment recorded'
  end;
$$;

create function public.budget_v2_pras_payment_notifications(p_before bigint,p_count_only boolean)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  caller uuid := auth.uid();
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  return (
    with notifications as not materialized (
      select e.id,e.recorded_at,s.reference,pras_private.payment_notification_title(e.event) as title,
        r.event_id is null as unread
      from pras_private.payment_drafts d
      join pras_private.payment_request_events e on e.draft_id=d.id
      join pras_private.payment_request_submissions s on s.draft_id=d.id
      left join pras_private.payment_notification_reads r on r.user_id=caller and r.event_id=e.id
      where d.created_by=caller and e.actor_id<>caller
        and pras_private.payment_notification_title(e.event) is not null
    )
    select jsonb_build_object(
      'unread',(select count(*) from (select 1 from notifications where unread limit 100) counted),
      'items',coalesce((
        select jsonb_agg(jsonb_build_object('id',q.id::text,'reference',q.reference,
          'title',q.title,'recorded_at',q.recorded_at,'unread',q.unread) order by q.id desc)
        from (
          select * from notifications where p_count_only is false and (p_before is null or id<p_before)
          order by id desc limit 21
        )q
      ),'[]'::jsonb)
    )
  );
end;
$$;

create function public.budget_v2_pras_read_payment_notification(p_event bigint)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  caller uuid := auth.uid();
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  if not exists (
    select 1 from pras_private.payment_request_events e
    join pras_private.payment_drafts d on d.id=e.draft_id
    join pras_private.payment_request_submissions s on s.draft_id=d.id
    where e.id=p_event and d.created_by=caller and e.actor_id<>caller
      and pras_private.payment_notification_title(e.event) is not null
  ) then
    raise exception 'Payment notification is unavailable for this user' using errcode='42501';
  end if;
  insert into pras_private.payment_notification_reads(user_id,event_id)
    values(caller,p_event) on conflict do nothing;
end;
$$;

revoke all on function pras_private.payment_notification_title(text),
  public.budget_v2_pras_payment_notifications(bigint,boolean),
  public.budget_v2_pras_read_payment_notification(bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_payment_notifications(bigint,boolean),
  public.budget_v2_pras_read_payment_notification(bigint) to authenticated;
