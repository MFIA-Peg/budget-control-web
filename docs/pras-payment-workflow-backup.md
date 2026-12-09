# PRAS: Act on Behalf

The separate **Act on Behalf** panel is available to an active System Administrator or assigned company Finance Manager after two-step verification. Every delegated payment action requires fresh authenticator verification and a reason. Ordinary role assignments, identities and queues remain unchanged.

Supported existing payment steps:

- Submit or resubmit another requester's complete draft to Finance. The original owner is retained and must be able to submit in that cost center.
- Approve with a matching paying account or return to the requester at Finance Review. Legacy records awaiting funding selection go to Finance for that selection.
- Allocate Treasury funds or return to Finance.
- Decide either executive stage if the request requires it and that stage is currently pending, using a separate independent actor where required.
- Record a manual payment with its approved funding, date, receipt reference and proof, or send a confirmed unpaid payment back to Finance. This does not initiate a bank transfer.

The audit records the current actor, covered role (and original owner for requester submission), original stage and version, reason and timestamp, and is only retained for a completed action. Recent audit entries are company-scoped. Audited actions use existing validation, including budget, beneficiary, separation-of-duties, monetary limits, and liquidity controls. For approval, a backup cannot exceed the lowest configured limit among active holders of the covered role or the acting user's own applicable limit.

This feature does not author or edit other users' drafts, change ordinary access or stage policy, or allow acting on behalf for receipts, transfers, FX, beneficiary intake/approval, bank-account approval, or role administration. It does not apply to non-PRAS portals.

## Local validation

Use a disposable harness; neither test needs production access or credentials.

```sh
npm install --prefix /tmp/pras-test-tools @electric-sql/pglite@0.3.15 playwright
NODE_PATH=/tmp/pras-test-tools/node_modules node tests/pras-payment-backup-db.mjs
NODE_PATH=/tmp/pras-test-tools/node_modules node tests/pras-payment-backup-browser.mjs
```

The browser test uses Playwright's installed Chromium by default; set `CHROMIUM_EXECUTABLE` to a compatible Chromium executable if needed. Production rollout requires applying the migration before exposing the panel; if a permission predicate changed in newer PRAS work, this migration intentionally rejects instead of replacing that work.
