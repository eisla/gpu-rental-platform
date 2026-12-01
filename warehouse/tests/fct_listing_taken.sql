-- A listing has a lease exactly when it was taken, and rents between 0 and the minutes it offered;
-- a listing whose lease was cancelled rents 0.
select listing_id, status, lease_id, listed_minutes, rented_minutes
from {{ ref('fct_listing') }}
where (status = 'taken') <> (lease_id is not null)
    or rented_minutes > listed_minutes
    or rented_minutes < 0
    or (rented_minutes <> 0 and lease_id in (select lease_id from {{ ref('fct_lease') }} where status = 'cancelled'))
