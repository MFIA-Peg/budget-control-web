# Act on Behalf: release checks

This is an acceptance checklist, not a list of supported operations. Confirm the supported actions and any omissions in the release notes.

A Finance Manager or System Administrator uses their own account when the person responsible for a pending task cannot complete it. Ordinary buttons and permissions are unchanged. Do not use this flow to impersonate another user, skip a stage, change data ownership, or count one person twice where approval independence is required.

## Required checks in each portal

- A regular user, disabled manager, or unsigned request cannot use the privileged API, even if it calls the endpoint directly. A manager can act only within the scope their role is authorized to supervise. A supplied account ID, role, or company in the client is never proof of authorization.
- The UI makes the exceptional action distinct from normal approval. It identifies the record and current step and asks for a nonblank reason before proceeding. Refreshing, cancelling, or merely opening the dialog does not change a record.
- The database checks the current record, version and step under lock. Two conflicting submissions cannot both succeed. The history preserves the original assignment or role and attributes the new event to the signed-in actor, with time and reason. A failed or rolled-back operation leaves no successful override entry.
- Use only synthetic fixture records. Verify that unrelated transactions, historical events, and prior ownership remain unchanged. Do not exercise workflow writes on production data for verification.

| Portal | Positive case | Negative case |
| --- | --- | --- |
| Supplier Pricing / Vendor PO | Act on assigned review lines; follow technical or direct purchasing path and keep accepted offer IDs, quantity, delivery date, and opaque project-manager offers intact. Record issuer action on the approved supplier/revision only. | Rejected or returned lines do not enter the next approval. A supervisor cannot change a finalized award or record issuance without a valid approved route and reference. |
| Project Budgeting | Act on an existing draft or pending budget review/approval through the regular workflow. Event history distinguishes the backup operator. | A stale version, a budget outside scope, or an attempted review/approval by the same person where prohibited is rejected. Approved baselines and actual costs are not overwritten by a workflow action. |
| PRAS / Payments | Advance only the current step when existing company, limit, review, budget, liquidity, and evidence rules permit it. | Independent roles remain independent. Reject a blocked beneficiary, closed period, out-of-scope company, stale request, or missing proof when applicable. The app never executes an external bank payment for the operator. |

Run the tests with separate identities for regular user, Finance Manager, System Administrator, out-of-scope manager, and prior actor. Use at least one stale-version attempt and refresh the live queue after publishing to confirm the expected UI is served. Passing database and simulated browser tests does not establish successful acceptance in a real signed-in session.

## Run the local fixtures

Use Node.js 22+ on Linux. From the repository root install the fixture dependencies (not shipped to the portal):

```sh
npm install --no-save --no-package-lock @electric-sql/pglite@0.6.3 @sparticuz/chromium@158.0.1 playwright@1.65.2
node tests/project-budgeting-on-behalf.mjs
node tests/project-budgeting-on-behalf-browser.mjs
node tests/pricing-line-act-on-behalf.mjs
node tests/pricing-line-act-on-behalf-ui.mjs
```
