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
- A dynamic decision brief compares quote coverage and like-for-like complete totals, highlights payment-term advantages separately, and explains missing quotes without applying an opaque weighted score or auto-selecting an award.

The Excel workbook is used as an item source only; the fixed supplier columns are not part of the application design.

## Database

The two Supplier Pricing migrations are in `supabase/migrations/` and have been applied to the `Budget Controlling` Supabase project:

1. `20261202170000_supplier_pricing_foundation.sql` creates the new Pricing tables, enables RLS, and grants the initial Pricing Administrator role to active accounts that already hold both Finance Administrator and System Administrator roles.
2. `20261202173000_supplier_pricing_rpc.sql` defines guarded RPCs for access, saving, history, role management, submission, and approval.

Direct client access to Pricing tables is revoked. The browser calls the public RPC wrappers with the existing Supabase Auth session; no service-role key is used.

## Current rollout state

The Supplier Pricing workspace is merged into `main`. Its migrations are applied to the existing `Budget Controlling` project in the `budget_v2` schema. They add isolated Pricing tables and RPCs without changing existing Budget records. Confirm the Cloudflare Pages deployment before using the workspace.

Transfer of approved comparisons into Budget is intentionally deferred.

### Temporary passwords for new accounts

In **User Administration → Add user**, set the account and its permissions, then choose **Save & Close**. Copy the system-generated temporary password from the one-time dialog and share it privately. The new user signs in from **Workspace Home**, chooses a different password, then signs in again. Until then, a temporary session cannot access the Data API or private files. Existing passwords and roles are not changed. A System Administrator can use **Reset password** on another active user to immediately revoke the old password and sessions and display a new eight-character temporary password once. The user changes it on the next sign-in. This action is not available on the administrator’s own account.

Deploy the first-login SQL migration, the updated `user-admin` Edge Function (with JWT verification enabled), and then the Pages UI, in that order. Verify the existing Workspace Home access, the Data API guard, and both password screens before enabling onboarding. Do not roll back the API guard while any new account is still pending.

### Assigning data entry and Vendor PO issuance together

In **User Administration → Edit user → Workflow Role**, a System Administrator can select **Data Entry + Vendor PO Issuer**. Choose **Data Entry Departments** and **Vendor PO Issuer Departments** independently, then save. The combined role does not grant purchasing review or final approval. Existing workflow rules continue to require final financial approval and prevent issuing a Vendor PO from a comparison the user created.

### Supplier alternatives and price notes

Use **Add alternative** below the original item code in Supplier Offers. Each alternative is a separate colored row under the original item, without an item code, with its own name and delete button. Add as many rows as needed and enter quotes for one or more suppliers on each row. Use **Price note** near any original or alternative price. The **Net % vs lowest** column compares with the lowest current original offer; the alternative’s historical comparison is displayed separately, using the original item’s weighted average for its unit. Alternatives are excluded from original-price ranking and never create catalog items. The item-by-item workflow still approves at most one of the offers for the requested item. Issuance identifies the selected alternative, and blind review continues to omit free-text price notes.
