# Budget Control Gate | Pilot release

Independent entry point: `budget-gate.html`. Existing `index.html`, Supplier Pricing pages,
employees, assignments and financial records are unchanged. The gate starts empty and
shares only authorized Client Purchase Requests, Projects, Customers, Departments, identity
and scoped pricing data. Existing Budget transactions are not imported.

## Scope and workflow

- Each Client Purchase Request can use multiple departments and work packages. The project
  model selects Build & Operate, Industrial Construction & Fabrication, Supply & Trading,
  or Technical Services. Budget lines carry the purchase unit, quantity, rate, month,
  work package and cost class (fixed, variable, mixed or capital).
- The original and latest approved annual/project budget are separate display values.
  Budget and remaining forecast versions follow creator draft → assigned Project Manager
  → independent Finance Manager; reviewers can return a version with reason. Approved
  versions are immutable. New budget versions start from the last approved lines.
- The transaction register belongs to the Gate only. It accepts ledger costs manually
  or as a previewed Excel tab-separated batch. Finance can separately enter planned
  billing, issued invoices, linked receipts and payments. References are unique per
  request/type/line; a bad row rolls back its entire batch. Receipt allocations cannot
  exceed the outstanding balance. Posted rows are read-only in this pilot.
- Portfolio and request-level controls, monthly bars, department and cost-class reports,
  cash/receivables, report-mode A4 PDF/print and CSV summary. Currency is SAR; external
  rate assumptions can be documented in the planning basis. No FX engine or tax posting.
- Pricing link follows the same request and only existing pricing permissions. Shows
  awarded amounts and recorded vendor PO status separately. Authorized creators can
  explicitly copy an awarded line as an **unsaved estimate** into a budget draft.
  This does not issue a purchase order, record a cost, reserve a budget or modify a comparison.
- Estimate at completion = recorded cost through approved forecast cut-off + user-entered
  remaining open commitments + user-entered uncommitted forecast. Only net outstanding
  balances should be included; pricing awards are **not** automatically recognized as liabilities.
- Combined project cost-control totals include capital while displaying it separately.
  They are not accounting profit. No fixed-asset depreciation lifecycle, journal posting,
  capitalization decision engine, supplier invoice matching, or financing model in this pilot.

## Permissions and isolation

Order-level totals require access to all linked departments and all historical department
allocations in this Gate. A single-department user cannot see a shared order's consolidated
totals without broader view permission. The assigned Project Manager also needs full
review rights and cannot review their own draft. Final approval requires a separate
Finance Manager. Preview/demo role switching is in-memory only and never calls Supabase.

The private schema uses RLS, denies direct access, and exposes authenticated RPCs with
explicit checks. Deployment is additive. Apply the reviewed migration before making the
page available. To disable the pilot, unpublish the page or revoke only its RPC grants;
do not drop the schema after real records have been posted.

## Reproduce the fixture

From repo root, install `@electric-sql/pglite` outside production and run
`node tests/budget-gate-fixture.cjs` (adjust `NODE_PATH` if installed externally).
The fixture creates its own disposable DB and checks order permissions, version locks,
independent reviews, pricing visibility, posted transactions, batch rollback, duplicates,
receipt allocation and forecast as-of date. The UI was also exercised on desktop and
mobile with synthetic inputs, including CSV/print and in-memory review roles.
