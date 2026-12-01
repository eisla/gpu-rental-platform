-- Known answers for the economics view, from docs/releasing-prototype/stories.md (April, the prototype's week).
-- economics_reconciles checks that nothing is lost or doubled; this checks that the rules are right:
-- which legs count as primary revenue, re-lease take and refunds, and the book's billable minutes.
--   S8  story 1: O's 504.00 primary, R's re-lease take 62.625, scrubs inside O's lease billable
--   S6  story 2: P's 504.00 primary, S's take 71.625, refunds -18.00 (P) - 4.50 (S's take); 360 minutes out
--   S7  cancelled handover: V's 504.00 primary, refund -16.50 for 330 maintenance minutes, no take
--   S9  spot recall: T's 200.40 in arrears + U's 252.00; the 30-minute scrub between them is unleased
with expected (server_id, billable_minutes, primary_revenue, re_lease_take, refunds) as (
    select '86cfb89bda27c54a27d9d57137972f87', 10080, 504.00, 62.625, 0
    union all select '156f75f2b2552a7a1a50df1bda7f91ed', 9720, 504.00, 71.625, -22.50
    union all select '373437ca6b7b45027d5b4032a6ffcf36', 9750, 504.00, 0, -16.50
    union all select 'a3a56d5ea53526f3d789faa8c45796eb', 10050, 452.40, 0, 0
)

select x.*, e.billable_minutes as got_minutes, e.primary_revenue as got_primary,
       e.re_lease_take as got_take, e.refunds as got_refunds
from expected x
left join {{ ref('economics_server_month') }} e
    on e.server_id = x.server_id and e.month_start = '2026-04-01'
where e.server_id is null
   or e.billable_minutes <> x.billable_minutes
   or e.primary_revenue <> x.primary_revenue
   or e.re_lease_take <> x.re_lease_take
   or e.refunds <> x.refunds
