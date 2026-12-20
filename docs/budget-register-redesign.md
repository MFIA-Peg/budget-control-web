# Project Budget register redesign

The register is the default landing screen. New Budget opens the header and estimate editor; Open uses the persisted budget and current workflow rights. Add Actual Costs is separate and only available on approved budgets with the assigned actual-entry rights. The budget reference remains stable if a provisional estimate acquires a client purchase order.

- Contract value excluding VAT and the expressly entered inclusive value are stored with the budget document. The canonical order's recorded positive net value is authoritative. The older generated 15% gross is deliberately not represented as an explicitly recorded inclusive amount.
- The eighth direct cost category is administrative and general costs. Existing percentage allocations remain supported but a direct administrative category cannot be combined with a legacy administrative rate for the same entry lane. Direct administrative costs are excluded from the percentage base.
- Excel imports are constrained to the current plan/actual lane and older supported worksheets remain compatible. Financial approval and company/department scope are unchanged.
- The new migration replaces only existing functions and does not drop objects or rewrite documents. The old budget_v2 tables were audited: the absence of current budget rows does not demonstrate these tables are unused; several are referenced by pricing, finance, training and monthly reporting. They must not be removed until a dependency inventory and a tested restore prove the change safe.

Verification: isolated PostgreSQL fixture for project value validation, administrative costs, actual-only scope and master catalog; real Chromium using synthetic RPC data for create/convert/search/open, actuals, tabs, dashboard and role gates; rental and on-behalf browser regression at desktop/mobile sizes. No production credentials or data are used by tests.
