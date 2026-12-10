create function pras_private.base_review_mfa_ok()
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select coalesce(auth.jwt()->>'aal' = 'aal2', false)
    and exists (
      select 1 from auth.sessions s
      where s.id = nullif(auth.jwt()->>'session_id','')::uuid and s.user_id = auth.uid()
        and (s.not_after is null or s.not_after > now())
    )
    and exists (select 1 from auth.mfa_factors f where f.user_id = auth.uid() and f.status = 'verified');
$function$;

create table pras_private.portal_sessions (
  session_id uuid primary key references auth.sessions(id) on delete cascade,
  user_id uuid not null,
  last_active_at timestamptz not null,
  closed_at timestamptz
);
create table pras_private.portal_session_audit (
  session_id uuid primary key,
  user_id uuid not null,
  display_name text not null,
  opened_at timestamptz not null,
  last_active_at timestamptz not null,
  signed_out_at timestamptz
);
create index pras_portal_session_audit_opened_idx on pras_private.portal_session_audit(opened_at desc,session_id);
alter table pras_private.portal_sessions enable row level security;
alter table pras_private.portal_session_audit enable row level security;
revoke all on table pras_private.portal_sessions,pras_private.portal_session_audit from public,anon,authenticated;

create or replace function pras_private.review_mfa_ok()
returns boolean language sql stable set search_path = '' as $$
  select pras_private.base_review_mfa_ok() and exists (
    select 1 from pras_private.portal_sessions p
      where p.session_id=nullif(auth.jwt()->>'session_id','')::uuid and p.user_id=auth.uid()
        and p.closed_at is null and p.last_active_at>now()-interval '30 minutes'
  );
$$;

create function public.budget_v2_pras_touch_session()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  sid uuid:=nullif(auth.jwt()->>'session_id','')::uuid;
  actor uuid:=auth.uid();
  activity pras_private.portal_sessions;
  moment timestamptz;
begin
  if not public.budget_v2_pras_access() then return jsonb_build_object('state','denied'); end if;
  if sid is null or not exists(select 1 from auth.sessions where id=sid and user_id=actor and (not_after is null or not_after>now())) then
    return jsonb_build_object('state','expired');
  end if;

  select * into activity from pras_private.portal_sessions where session_id=sid for update;
  moment:=clock_timestamp();
  if found and (activity.user_id is distinct from actor or activity.closed_at is not null or activity.last_active_at<=moment-interval '30 minutes') then
    return jsonb_build_object('state','expired');
  end if;
  if not pras_private.base_review_mfa_ok() then return jsonb_build_object('state','mfa_required'); end if;

  if activity.session_id is null then
    insert into pras_private.portal_sessions(session_id,user_id,last_active_at) values(sid,actor,moment) on conflict do nothing;
    if found then
      insert into pras_private.portal_session_audit(session_id,user_id,display_name,opened_at,last_active_at)
      select sid,actor,m.display_name,moment,moment from budget_v2.members m where m.user_id=actor;
    end if;
    select * into activity from pras_private.portal_sessions where session_id=sid for update;
    moment:=clock_timestamp();
    if activity.user_id is distinct from actor or activity.closed_at is not null or activity.last_active_at<=moment-interval '30 minutes' then
      return jsonb_build_object('state','expired');
    end if;
  end if;

  if activity.last_active_at<moment-interval '15 seconds' then
    update pras_private.portal_sessions set last_active_at=moment where session_id=sid;
    update pras_private.portal_session_audit set last_active_at=moment where session_id=sid;
    activity.last_active_at:=moment;
  end if;
  return jsonb_build_object('state','ready','remaining_ms',greatest(0,
    floor(extract(epoch from (activity.last_active_at+interval '30 minutes'-moment))*1000)));
end;
$$;

create function public.budget_v2_pras_close_session()
returns void language plpgsql security definer set search_path = '' as $$
declare sid uuid:=nullif(auth.jwt()->>'session_id','')::uuid; moment timestamptz:=clock_timestamp();
begin
  update pras_private.portal_sessions set closed_at=moment where session_id=sid and user_id=auth.uid()
    and closed_at is null and last_active_at>moment-interval '30 minutes';
  if found then update pras_private.portal_session_audit set signed_out_at=moment where session_id=sid; end if;
end;
$$;

create function public.budget_v2_pras_session_audit(p_page integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform pras_private.require_admin();
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid session audit page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q)-'session_id' order by q.opened_at desc,q.session_id) from (
    select a.session_id,a.display_name,a.opened_at,a.last_active_at,
      case when a.signed_out_at is not null then 'signed_out'
        when not exists(select 1 from auth.sessions s where s.id=a.session_id and (s.not_after is null or s.not_after>now())) then 'auth_ended'
        when a.last_active_at<=now()-interval '30 minutes' then 'idle_expired'
        else 'active' end as status
    from pras_private.portal_session_audit a where a.opened_at>=now()-interval '24 months'
    order by a.opened_at desc,a.session_id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;
revoke all on function pras_private.base_review_mfa_ok(),public.budget_v2_pras_touch_session(),
  public.budget_v2_pras_close_session(),public.budget_v2_pras_session_audit(integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_touch_session(),public.budget_v2_pras_close_session(),
  public.budget_v2_pras_session_audit(integer) to authenticated;
