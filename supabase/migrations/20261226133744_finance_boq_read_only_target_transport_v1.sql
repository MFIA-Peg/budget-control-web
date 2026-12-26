-- PRAS transport only. No public entry point; no business table writes.
begin;
create extension if not exists http with schema extensions;
-- The extension was absent on the checked target. Limit newly installed HTTP
-- functions to trusted owners; do not grant generic outbound HTTP to app roles.
do $$declare f record;begin
 for f in select p.oid::regprocedure as signature from pg_proc p join pg_depend d on d.classid='pg_proc'::regclass and d.objid=p.oid and d.refclassid='pg_extension'::regclass and d.deptype='e' join pg_extension e on e.oid=d.refobjid where e.extname='http' loop
 execute format('revoke execute on function %s from public,anon,authenticated,service_role',f.signature);
 end loop;
end$$;
create schema finance_boq_bridge_private;
revoke all on schema finance_boq_bridge_private from public,anon,authenticated,service_role;
create table finance_boq_bridge_private.config (
 singleton boolean primary key default true check(singleton),
 secret_id uuid not null unique,
 source_public_key text not null check(length(source_public_key)>20)
);
alter table finance_boq_bridge_private.config enable row level security;
revoke all on all tables in schema finance_boq_bridge_private from public,anon,authenticated,service_role;
create function finance_boq_bridge_private.fetch_source(p_action text,p_po bigint default null,p_invoice bigint default null,p_erp text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare token text; api_key text; req extensions.http_request; resp extensions.http_response; payload jsonb; result jsonb;
begin
 if not (p_action='health' and p_po is null and p_invoice is null and p_erp is null)
 and not (p_action='invoice' and p_po>0 and p_invoice>0 and p_erp is not null and length(p_erp) between 1 and 200)
 and not (p_action='advance' and p_po>0 and p_invoice is null and p_erp is not null and length(p_erp) between 1 and 200)
 then raise exception 'Invalid source read operation';end if;
 select v.decrypted_secret,c.source_public_key into token,api_key from finance_boq_bridge_private.config c join vault.decrypted_secrets v on v.id=c.secret_id;
 if token is null or length(token)<>64 or api_key is null then raise exception 'Source read bridge not configured';end if;
 payload:=jsonb_build_object('p_action',p_action,'p_po',p_po,'p_invoice',p_invoice,'p_erp',p_erp);
 begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS','4000');
  perform extensions.http_set_curlopt('CURLOPT_CONNECTTIMEOUT_MS','2000');
  perform extensions.http_set_curlopt('CURLOPT_FOLLOWLOCATION','0');
  req:=row('POST','https://hxhfjmtjibwkkbpakopt.supabase.co/rest/v1/rpc/finance_boq_source_read_v1',array[extensions.http_header('apikey',api_key),extensions.http_header('x-pras-read-token',token)],'application/json',payload::text)::extensions.http_request;
  select * into resp from extensions.http(req);
  perform extensions.http_reset_curlopt();
 exception when others then
  perform extensions.http_reset_curlopt();
  raise exception 'Source read bridge unavailable';
 end;
 if resp.status<>200 or resp.content is null or octet_length(resp.content)>2097152 then raise exception 'Source rejected or incomplete snapshot';end if;
 begin result:=resp.content::jsonb;exception when others then raise exception 'Invalid source response';end;
 if jsonb_typeof(result) is distinct from 'object' or result->>'protocol' is distinct from '1' then raise exception 'Invalid source protocol';end if;
 return result;
end$$;
revoke all on function finance_boq_bridge_private.fetch_source(text,bigint,bigint,text) from public,anon,authenticated,service_role;
commit;
