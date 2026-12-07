# ERP interface and procurement reports

All workspace pages load `erp-theme.css` after their feature styles. Use the shared canvas,
navy page header, teal primary action, neutral secondary action, danger style, and keyboard
focus treatment. Navigation remains an HTML link even when styled as a button. Use
a panel heading for the title and right-aligned report actions, and the dialog footer for
save/send. Keep horizontal scroll on the data table rather than on the entire workspace.
Feature styles may adjust content layout, but not introduce another general palette.

## Report definitions

| Report | What its result represents |
| --- | --- |
| Supplier Comparison Report | Original offers only in the price ranking; all tied suppliers are shown. Alternatives and the actually selected bid are separate. Historical change is versus the lowest recorded SAR price for the same item and unit; the weighted average is shown separately. The report screen, A4 print and workbook use that benchmark. |
| Comparison Draft Preview | Current unsaved form values only. Previewing or printing does not save or send the comparison. |
| Open Comparison Status | Authorized open comparisons, with counts by current item stage. A stage can coexist with other stages on the same comparison; issuance and finance counts only include comparisons with at least one item awaiting the action. |
| Materials by Client Purchase Request | Quoted open items and approved items are separate. The awarded bid (including a selected alternative) drives the approved price and amount. Issued references stay visible even if other lines are returned. Authorized closed requests with relevant comparisons can also be selected. This report explicitly labels its historical benchmark as the weighted average. |
| Completed Comparisons | Finally approved or closed-rejected comparisons. A legacy comparison still waiting for an external PO reference is not a completed record. Any recorded issue is identified without inferring external issuance from financial approval. |
| Completed Workflow Movements | Workflow events already completed for the allowed scope, rather than an inventory of all issued purchase orders. |
| Approved Item and Supplier History | Approved historical comparison participation and wins; not purchased quantities or prices. A supplier's denominator is participations in approved comparisons, not the number of quotes submitted. |
| Historical Purchases by Item | One row per item, recorded purchasing unit (normalizing known spelling aliases), and currency. Weighted average = quantity-weighted purchase value divided by total quantity. A missing unit does not produce a comparable unit price. |
| Historical Purchases by Supplier | Purchase-line count, unique items and purchase value per supplier and currency. No cross-unit average or cross-currency sum. |
| Historical Purchases by Group | Totals per main group, sub-group and currency; unassigned records are separately identifiable. |
| Historical Purchase Details | Individual purchase lines with the actual recorded unit. All historical purchasing views apply the same filters. Detail pages and export use stable date/id paging; summary KPI counts are not based on a limited page. |
| Preliminary Pricing Reviews | Market pricing and its review/link/archive decisions, not a purchase approval or order. |
| Returned Revision Report | Only the relevant returned items in the numbered revision. Previously approved lines are not reintroduced. |

The historical query endpoints have a new suffix so the previous UI can continue working
while the database changes and Pages release are rolled out. No report change revises
existing approvals, prices, user permissions, or issues an external purchase order.
