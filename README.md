# Budget Control and Supplier Pricing

## Supplier Pricing portal

Supplier Pricing is an independent workspace that shares the Budget Control sign-in. Users see the Pricing entry point only when they have an active Pricing permission. Budget and Pricing roles are stored separately.

The portal interface is English. It supports:

- Importing comparison items from Excel with column mapping.
- Adding any number of suppliers.
- Recording gross unit price, discount percentage, and supplier payment terms per comparison.
- Calculating net unit prices and line totals in SAR. A missing offer is stored as no offer; a no-discount offer is stored as 0%.
- Saving a draft, retrieving the user's comparison history, and submitting a comparison for approval.
- Pricing administrators manage Pricing roles, approve or return submitted comparisons, and cannot approve their own submissions.

The Excel workbook is used as an item source only; the fixed supplier columns are not part of the application design.

## Database

The two staged migrations are in `supabase/migrations/`:

1. `20261202170000_supplier_pricing_foundation.sql` creates the new Pricing tables, enables RLS, and grants the initial Pricing Administrator role to active accounts that already hold both Finance Administrator and System Administrator roles.
2. `20261202173000_supplier_pricing_rpc.sql` defines guarded RPCs for access, saving, history, role management, submission, and approval.

Direct client access to Pricing tables is revoked. The browser calls the public RPC wrappers with the existing Supabase Auth session; no service-role key is used.

## Current rollout state

These changes are on `feature/supplier-pricing-portal`. They have not been deployed, and the migrations have not been applied to Supabase. The connected Supabase project is on a plan that does not support database branches, so the migrations must first be reviewed and run against a separate development project before production rollout. Do not apply them to production as a test.

Transfer of approved comparisons into Budget is intentionally deferred.
