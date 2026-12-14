# Central assignments staging branch

This branch preserves existing authentication and membership tables. Apply workspace-acl-staging.sql only to an isolated database with the workspace schema. In a Windows or Linux Node environment with @electric-sql/pglite installed, run node access-model/test-workspace-acl.cjs. That test bootstraps a fresh PostgreSQL-compatible instance and does not require live credentials. For the administration screen, serve the branch against a staging workspace and sign in with an existing staging system administrator.

The branch saves department, portal, role and permission selections in a single optimistic-concurrency transaction. The approved role catalog and the crosswalk to the current runtime roles are still required before roll-out. No legacy permissions are migrated or removed. The fixture create/edit functions demonstrate the central authorization rule at a database boundary.

## Production cutover gates

1. Inventory and reconcile every legacy role, department, project and company scope. Confirm the catalog with the business owner. Preserve existing roles and report any grant with no equivalent.
2. Integrate the private scope predicate into each actual portal backend, including read, write, reports, file handling and direct data routes. Resolve scope from stored records on existing-record operations. For PRAS retain company and project isolation as additional conditions.
3. Keep record-level separation of approval and execution in the actual action handlers. Never replace workflow checks with permission names alone.
4. Rehearse the migration on an isolated Supabase environment with existing-account test users and the real portal endpoints. Verify the exact create-only pricing case, cross-department denials and single-branch revocation. Confirm opening the tree reloads the saved state.
5. Cut over only after equivalent legacy and central decisions have been reconciled and rollback has been rehearsed. Switch UI, routes and authorization together; do not permit legacy grants to bypass a centrally disabled branch.
