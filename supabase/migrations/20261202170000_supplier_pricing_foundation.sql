-- Supplier pricing foundation. Review and apply in a development environment first.
-- This migration is intentionally stored on the feature branch and is NOT applied to Supabase.

create table if not exists budget_v2.pricing_members (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('purchasing_rep', 'pricing_admin')),
  active boolean not null default true,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- The currently designated joint Finance/System administrator receives the initial Pricing admin grant.
insert into budget_v2.pricing_members(user_id,role,active)
select user_id,'pricing_admin',true from budget_v2.members
where active and finance_admin and system_admin
on conflict (user_id) do update set role='pricing_admin',active=true,updated_at=now();

create table if not exists budget_v2.pricing_suppliers (
  id bigint generated always as identity primary key,
  name text not null check (length(btrim(name)) between 1 and 200),
  phone text,
  email text,
  is_active boolean not null default true,
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index if not exists pricing_suppliers_name_uq
  on budget_v2.pricing_suppliers (lower(btrim(name)));

create table if not exists budget_v2.pricing_comparisons (
  id bigint generated always as identity primary key,
  comparison_no text not null unique,
  title text not null check (length(btrim(title)) between 1 and 300),
  comparison_date date not null default current_date,
  notes text,
  status text not null default 'draft'
    check (status in ('draft', 'submitted', 'approved', 'returned', 'cancelled')),
  target_order_id bigint references budget_v2.orders(id),
  created_by uuid not null references auth.users(id),
  submitted_at timestamptz,
  approved_by uuid references auth.users(id),
  approved_at timestamptz,
  returned_by uuid references auth.users(id),
  returned_at timestamptz,
  return_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((status <> 'approved') or (approved_by is not null and approved_at is not null))
);

create table if not exists budget_v2.pricing_items (
  id bigint generated always as identity primary key,
  comparison_id bigint not null references budget_v2.pricing_comparisons(id) on delete cascade,
  line_no integer not null check (line_no > 0),
  description text not null check (length(btrim(description)) between 1 and 1000),
  model_year integer check (model_year between 1900 and 2200),
  quantity numeric(15,3) not null check (quantity > 0),
  unit text not null check (length(btrim(unit)) between 1 and 50),
  target_department_id bigint references budget_v2.departments(id),
  target_category_code text references budget_v2.categories(code),
  target_budget_date date,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (comparison_id, line_no),
  unique (comparison_id, id)
);

create table if not exists budget_v2.pricing_comparison_suppliers (
  id bigint generated always as identity primary key,
  comparison_id bigint not null references budget_v2.pricing_comparisons(id) on delete cascade,
  supplier_id bigint not null references budget_v2.pricing_suppliers(id),
  supplier_name_snapshot text not null,
  supplier_phone_snapshot text,
  payment_terms text,
  offer_valid_until date,
  delivery_notes text,
  quote_file_path text,
  created_at timestamptz not null default now(),
  unique (comparison_id, supplier_id),
  unique (comparison_id, id)
);

create table if not exists budget_v2.pricing_offers (
  id bigint generated always as identity primary key,
  comparison_id bigint not null,
  item_id bigint not null,
  comparison_supplier_id bigint not null,
  gross_unit_price_sar numeric(15,2) not null check (gross_unit_price_sar >= 0),
  discount_percent numeric(5,2) not null default 0
    check (discount_percent >= 0 and discount_percent <= 100),
  net_unit_price_sar numeric(15,2)
    generated always as (round(gross_unit_price_sar * (1 - discount_percent / 100), 2)) stored,
  notes text,
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key (comparison_id, item_id)
    references budget_v2.pricing_items(comparison_id, id) on delete cascade,
  foreign key (comparison_id, comparison_supplier_id)
    references budget_v2.pricing_comparison_suppliers(comparison_id, id) on delete cascade,
  unique (comparison_id, item_id, comparison_supplier_id),
  unique (comparison_id, item_id, id)
);

create table if not exists budget_v2.pricing_awards (
  comparison_id bigint not null,
  item_id bigint not null,
  offer_id bigint not null,
  selected_by uuid not null references auth.users(id),
  selected_at timestamptz not null default now(),
  reason text,
  primary key (comparison_id, item_id),
  foreign key (comparison_id, item_id)
    references budget_v2.pricing_items(comparison_id, id) on delete cascade,
  foreign key (comparison_id, item_id, offer_id)
    references budget_v2.pricing_offers(comparison_id, item_id, id)
);

create table if not exists budget_v2.pricing_import_batches (
  id bigint generated always as identity primary key,
  comparison_id bigint not null references budget_v2.pricing_comparisons(id) on delete cascade,
  source_filename text not null,
  imported_by uuid not null references auth.users(id),
  rows_seen integer not null default 0 check (rows_seen >= 0),
  rows_imported integer not null default 0 check (rows_imported >= 0),
  validation_summary jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create table if not exists budget_v2.pricing_budget_transfers (
  id bigint generated always as identity primary key,
  comparison_id bigint not null references budget_v2.pricing_comparisons(id),
  target_order_id bigint not null references budget_v2.orders(id),
  target_project_id bigint not null references budget_v2.projects(id),
  target_revision integer not null check (target_revision >= 0),
  status text not null default 'draft_created'
    check (status in ('draft_created', 'reviewed', 'cancelled')),
  transferred_by uuid not null references auth.users(id),
  transferred_at timestamptz not null default now(),
  unique (comparison_id, target_revision)
);

create table if not exists budget_v2.pricing_budget_transfer_lines (
  transfer_id bigint not null references budget_v2.pricing_budget_transfers(id) on delete cascade,
  comparison_id bigint not null,
  item_id bigint not null,
  award_offer_id bigint not null,
  target_department_id bigint not null references budget_v2.departments(id),
  target_category_code text not null references budget_v2.categories(code),
  target_budget_date date not null,
  amount_sar numeric(15,2) not null check (amount_sar >= 0),
  primary key (transfer_id, item_id),
  foreign key (comparison_id, item_id)
    references budget_v2.pricing_items(comparison_id, id),
  foreign key (comparison_id, item_id, award_offer_id)
    references budget_v2.pricing_offers(comparison_id, item_id, id)
);

create table if not exists budget_v2.pricing_audit_log (
  id bigint generated always as identity primary key,
  actor uuid references auth.users(id),
  entity_type text not null,
  entity_id bigint,
  action text not null,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists pricing_comparisons_status_date_idx
  on budget_v2.pricing_comparisons (status, comparison_date desc);
create index if not exists pricing_items_comparison_idx
  on budget_v2.pricing_items (comparison_id, line_no);
create index if not exists pricing_offers_item_idx
  on budget_v2.pricing_offers (comparison_id, item_id);
create index if not exists pricing_transfers_order_idx
  on budget_v2.pricing_budget_transfers (target_order_id, target_revision);

alter table budget_v2.pricing_members enable row level security;
alter table budget_v2.pricing_suppliers enable row level security;
alter table budget_v2.pricing_comparisons enable row level security;
alter table budget_v2.pricing_items enable row level security;
alter table budget_v2.pricing_comparison_suppliers enable row level security;
alter table budget_v2.pricing_offers enable row level security;
alter table budget_v2.pricing_awards enable row level security;
alter table budget_v2.pricing_import_batches enable row level security;
alter table budget_v2.pricing_budget_transfers enable row level security;
alter table budget_v2.pricing_budget_transfer_lines enable row level security;
alter table budget_v2.pricing_audit_log enable row level security;

revoke all on budget_v2.pricing_members from anon, authenticated;
revoke all on budget_v2.pricing_suppliers from anon, authenticated;
revoke all on budget_v2.pricing_comparisons from anon, authenticated;
revoke all on budget_v2.pricing_items from anon, authenticated;
revoke all on budget_v2.pricing_comparison_suppliers from anon, authenticated;
revoke all on budget_v2.pricing_offers from anon, authenticated;
revoke all on budget_v2.pricing_awards from anon, authenticated;
revoke all on budget_v2.pricing_import_batches from anon, authenticated;
revoke all on budget_v2.pricing_budget_transfers from anon, authenticated;
revoke all on budget_v2.pricing_budget_transfer_lines from anon, authenticated;
revoke all on budget_v2.pricing_audit_log from anon, authenticated;

revoke all on sequence budget_v2.pricing_suppliers_id_seq from anon, authenticated;
revoke all on sequence budget_v2.pricing_comparisons_id_seq from anon, authenticated;
revoke all on sequence budget_v2.pricing_items_id_seq from anon, authenticated;
revoke all on sequence budget_v2.pricing_comparison_suppliers_id_seq from anon, authenticated;
revoke all on sequence budget_v2.pricing_offers_id_seq from anon, authenticated;
revoke all on sequence budget_v2.pricing_import_batches_id_seq from anon, authenticated;
revoke all on sequence budget_v2.pricing_budget_transfers_id_seq from anon, authenticated;
revoke all on sequence budget_v2.pricing_audit_log_id_seq from anon, authenticated;

comment on table budget_v2.pricing_members is 'Pricing-module grants; independent from Budget membership.';
comment on table budget_v2.pricing_offers is 'Supplier-item offers. Discount percent applies to gross unit price; missing offers have no row.';
comment on table budget_v2.pricing_comparison_suppliers is 'Supplier participation and payment terms are recorded per comparison.';
comment on table budget_v2.pricing_budget_transfers is 'Traceable handoff to an unapproved Budget revision; application RPC must aggregate by Budget line key.';
