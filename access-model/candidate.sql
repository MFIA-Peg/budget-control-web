-- Staging authorization model. Existing application policies do not call this schema.
create schema access_candidate;
revoke all on schema access_candidate from public, anon, authenticated;

create table access_candidate.portal_access (
  user_id uuid not null, portal text not null, enabled boolean not null default true,
  primary key(user_id,portal)
);
create table access_candidate.roles (
  portal text not null, code text not null, primary key(portal,code)
);
create table access_candidate.role_assignments (
  user_id uuid not null, portal text not null, role_code text not null,
  primary key(user_id,portal,role_code),
  foreign key(user_id,portal) references access_candidate.portal_access,
  foreign key(portal,role_code) references access_candidate.roles
);
create table access_candidate.role_permissions (
  portal text not null, role_code text not null, permission_code text not null,
  primary key(portal,role_code,permission_code),
  foreign key(portal,role_code) references access_candidate.roles
);
create table access_candidate.department_assignments (
  user_id uuid not null, portal text not null, department_id text not null,
  primary key(user_id,portal,department_id),
  foreign key(user_id,portal) references access_candidate.portal_access
);

-- A permission grant is not authority to act on a particular transaction.
-- The portal must also enforce department scope and its transaction-level separation of duties.
create function access_candidate.role_permissions_for(p_user uuid,p_portal text)
returns table(permission_code text)
language sql stable set search_path = ''
as $$
  select distinct rp.permission_code
  from access_candidate.portal_access a
  join access_candidate.role_assignments ar using(user_id,portal)
  join access_candidate.role_permissions rp on rp.portal=ar.portal and rp.role_code=ar.role_code
  where a.user_id=p_user and a.portal=p_portal and a.enabled
  order by rp.permission_code
$$;
revoke all on all tables in schema access_candidate from public, anon, authenticated;
revoke all on all functions in schema access_candidate from public, anon, authenticated;
