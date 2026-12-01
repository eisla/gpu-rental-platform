-- Type and name only: contact and KYC fields never leave Postgres (design.md, warehouse #8), so stg_party carries no others.
{{ scd2_history('stg_party', 'party_id') }}
