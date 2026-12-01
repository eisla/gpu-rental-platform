-- Re-leasing prototype schema. Design and the decisions cited below: docs/releasing-prototype/design.md.
-- Apply to an empty Postgres 17 database:
--   psql -v ON_ERROR_STOP=1 -d <db> -f sql/schema.sql
-- Tests: sql/tests/invariants.sql. Invariant numbers (I1-I13) are from design.md;
-- constraint names and error messages carry them so a failure names the rule it broke.

create extension if not exists btree_gist;   -- = on scalars inside gist exclusion constraints (I1, I11)


-- 1. Reference ------------------------------------------------------------------------------

create table party (
    party_id    bigint generated always as identity primary key,
    party_type  text not null check (party_type in ('platform', 'customer', 'supplier')),
    name        text not null,
    created_at  timestamptz not null default now(),
    unique (party_id, party_type)                 -- target for typed FKs (supply_contract)
);
create unique index party_one_platform on party (party_type) where party_type = 'platform';

create table payment_instrument (
    instrument_id  bigint generated always as identity primary key,
    party_id       bigint not null references party,
    valid_from     timestamptz not null,
    valid_to       timestamptz,
    check (valid_to is null or valid_to > valid_from)
);

create table supply_contract (
    contract_id     bigint generated always as identity primary key,
    supplier_id     bigint not null,
    supplier_type   text not null default 'supplier' check (supplier_type = 'supplier'),
    term            tstzrange not null,
    upfront_amount  numeric(14,4) not null check (upfront_amount > 0),
    foreign key (supplier_id, supplier_type) references party (party_id, party_type),
    check (lower_inc(term) and not upper_inc(term) and not lower_inf(term) and not upper_inf(term))
);

-- I7: hardware moves only along these edges; decommissioned has no outgoing edge, so it is terminal.
create table allowed_transition (
    from_state       text not null,
    to_state         text not null,
    reason_required  text,                        -- not null: the event must carry this reason
    primary key (from_state, to_state)
);
insert into allowed_transition (from_state, to_state, reason_required) values
    ('none',         'initializing',   null),
    ('initializing', 'in_service',     null),
    ('initializing', 'maintenance',    null),
    ('in_service',   'scrubbing',      null),
    ('scrubbing',    'in_service',     null),
    ('scrubbing',    'maintenance',    null),
    ('in_service',   'maintenance',    null),
    ('maintenance',  'in_service',     null),
    ('maintenance',  'decommissioned', null),            -- manual or contract end
    ('in_service',   'decommissioned', 'contract_end'),
    ('initializing', 'decommissioned', 'contract_end'),
    ('scrubbing',    'decommissioned', 'contract_end');


-- 2. Hardware -------------------------------------------------------------------------------

create table server (
    server_id       text primary key,             -- trace hash; one contract per machine (design.md, model #3)
    contract_id     bigint not null references supply_contract,
    cluster_id      text not null,
    gpu_spec        text not null,
    gpu_count       int not null check (gpu_count > 0),
    available_from  timestamptz
);

create table hardware_event (
    event_id    bigint generated always as identity primary key,
    server_id   text not null references server,
    event_ts    timestamptz not null,
    from_state  text not null,
    to_state    text not null,
    reason      text not null check (reason in (
                    'delivered', 'bring_up_ok', 'bring_up_failed', 'tenant_change', 'scrub_ok',
                    'scrub_failed', 'planned', 'unplanned', 'repaired', 'manual', 'contract_end')),
    unique (server_id, event_ts),
    -- whole minutes, like lease periods, so billable minutes are whole and the book needs no rounding
    constraint hardware_event_minute check (date_trunc('minute', event_ts) = event_ts),
    constraint i7_allowed_transition foreign key (from_state, to_state) references allowed_transition
);

create view server_state as
select distinct on (server_id) server_id, to_state as state, event_ts as since
from hardware_event
order by server_id, event_ts desc;

-- Hardware state as intervals; billable minutes (lease − maintenance) are computed from this (settle_lease()).
create view hardware_interval as
select server_id, to_state as state, tstzrange(event_ts, lead(event_ts) over w) as during
from hardware_event
window w as (partition by server_id order by event_ts);

-- The trace extract (outputs/select_servers.csv, from sql/select_servers.sql). Days are relative to trace day 0.
create table usage_hour (
    server_id           text not null references server,
    day                 int not null,
    hour                int not null check (hour between 0 and 23),
    day_hr              int not null,
    used_gpu_hours      numeric(10,6) not null,  -- raw, may exceed capacity (DQ2)
    capacity_gpu_hours  int not null,
    occupancy           numeric(7,6) not null check (occupancy between 0 and 1),   -- capped
    label               text not null check (label in ('idle', 'mid', 'busy')),
    over_cap            boolean not null,
    primary key (server_id, day, hour),
    check (day_hr = day * 24 + hour)
);


-- 3. Commercial -----------------------------------------------------------------------------

create table listing (
    listing_id       bigint generated always as identity primary key,
    server_id        text not null references server,
    holder_id        bigint not null references party,
    holder_lease_id  bigint,                      -- null: the Platform lists its own inventory. FK below
    offer_period     tstzrange not null,          -- not "window": reserved in SQL (model #30)
    lease_type       text not null check (lease_type in ('fixed', 'spot')),
    all_or_nothing   boolean not null default false,
    price_per_min    numeric(10,6) not null check (price_per_min > 0),
    expires_at       timestamptz,
    status           text not null default 'open' check (status in ('open', 'taken', 'withdrawn', 'expired')),
    created_at       timestamptz not null default now(),
    unique (listing_id, server_id),
    check (lower_inc(offer_period) and not upper_inc(offer_period)
           and not lower_inf(offer_period) and not upper_inf(offer_period))
);

create table lease (
    lease_id               bigint generated always as identity primary key,
    server_id              text not null references server,
    lessor_id              bigint not null references party,
    lessee_id              bigint not null references party,
    parent_lease_id        bigint,
    listing_id             bigint,
    payment_instrument_id  bigint references payment_instrument,
    level                  smallint not null check (level in (1, 2)),
    lease_type             text not null check (lease_type in ('fixed', 'spot')),
    period                 tstzrange not null,
    price_per_min          numeric(10,6) not null check (price_per_min >= 0),
    take_rate              numeric(5,4) not null default 0 check (take_rate between 0 and 1),
    status                 text not null default 'pending_handover'
                               check (status in ('pending_handover', 'active', 'ended', 'cancelled')),
    end_reason             text check (end_reason in ('term_end', 'lessee_terminated', 'lessor_recalled', 'decommissioned')),
    recall_notice_at       timestamptz,
    created_at             timestamptz not null default now(),
    unique (lease_id, server_id),
    unique (listing_id),
    -- same-server guarantees (design.md, model #11)
    foreign key (parent_lease_id, server_id) references lease (lease_id, server_id),
    foreign key (listing_id, server_id) references listing (listing_id, server_id),
    -- check constraints run in name order, so i3 is reported before the others
    constraint i3_level_matches_parent check ((level = 1) = (parent_lease_id is null)),
    constraint lease_from_listing check (listing_id is not null or lessor_id = lessee_id),  -- else a capacity lease
    constraint lease_primary_take_zero check (level = 2 or take_rate = 0),                  -- model #26
    constraint lease_end_reason check ((status = 'ended') = (end_reason is not null)),
    constraint lease_spot_only_endings check (
        lease_type = 'spot' or (end_reason is distinct from 'lessee_terminated'
                                and end_reason is distinct from 'lessor_recalled'
                                and recall_notice_at is null)),
    constraint lease_period_shape check (
        lower_inc(period) and not upper_inc(period) and not lower_inf(period) and not upper_inf(period)
        and date_trunc('minute', lower(period)) = lower(period)
        and date_trunc('minute', upper(period)) = upper(period)),
    -- I1: one holder per server per minute at each level; a cancelled lease frees its slot
    constraint i1_one_holder exclude using gist (server_id with =, level with =, period with &&)
        where (status <> 'cancelled')
);

alter table listing add constraint listing_holder_lease
    foreign key (holder_lease_id, server_id) references lease (lease_id, server_id);

-- Access is the credentials; the lease is the entitlement (design.md, model #10).
create table access_grant (
    grant_id        bigint generated always as identity primary key,
    lease_id        bigint not null,
    server_id       text not null,
    scrub_event_id  bigint references hardware_event,     -- required after a previous holder (I5)
    granted_at      timestamptz not null,
    revoked_at      timestamptz,
    foreign key (lease_id, server_id) references lease (lease_id, server_id),
    check (revoked_at is null or revoked_at > granted_at),
    -- one set of credentials on a server at a time
    constraint access_one_holder exclude using gist (server_id with =, tstzrange(granted_at, revoked_at) with &&)
);


-- 4. Money ----------------------------------------------------------------------------------

create table settlement (
    settlement_id     bigint generated always as identity primary key,
    settlement_type   text not null check (settlement_type in ('lease', 'inference', 'supply')),
    kind              text not null default 'charge' check (kind in ('charge', 'refund')),
    lease_id          bigint references lease,
    customer_id       bigint references party,
    contract_id       bigint references supply_contract,
    settled_period    tstzrange not null,          -- not "interval": a type name (model #30)
    billable_minutes  int check (billable_minutes >= 0),
    created_at        timestamptz not null default now(),
    constraint settlement_one_source check (num_nonnulls(lease_id, customer_id, contract_id) = 1),
    constraint settlement_source_matches_type check (case settlement_type
        when 'lease'     then lease_id is not null
        when 'inference' then customer_id is not null
        else contract_id is not null end),
    check (lower_inc(settled_period) and not upper_inc(settled_period)
           and not lower_inf(settled_period) and not upper_inf(settled_period)),
    -- I11: an interval is settled once per source and kind; overlaps count, not just repeats
    constraint i11_lease_once     exclude using gist (lease_id with =, kind with =, settled_period with &&)
        where (settlement_type = 'lease'),
    constraint i11_inference_once exclude using gist (customer_id with =, kind with =, settled_period with &&)
        where (settlement_type = 'inference'),
    constraint i11_supply_once    exclude using gist (contract_id with =, kind with =, settled_period with &&)
        where (settlement_type = 'supply')
);

-- Amounts are signed: charge settlements post positive legs, refund settlements negative legs,
-- so I10 has one shape for both: sum(charge) = sum(lessor_credit) + sum(take).
-- Supply settlements post supplier +X and Platform −X, and net to 0.
create table ledger_entry (
    entry_id           bigint generated always as identity primary key,
    settlement_id      bigint not null references settlement,
    party_id           bigint not null references party,
    entry_type         text not null check (entry_type in ('charge', 'lessor_credit', 'take', 'supply_payment')),
    amount             numeric(14,4) not null check (amount <> 0),
    reverses_entry_id  bigint unique references ledger_entry,     -- I9: corrections are new entries
    posted_at          timestamptz not null default now()
);

create table invoice (
    invoice_id             bigint generated always as identity primary key,
    party_id               bigint not null references party,
    payment_instrument_id  bigint references payment_instrument,
    billing_month          daterange not null,
    total                  numeric(14,4) not null,
    issued_at              timestamptz not null default now(),
    unique (party_id, billing_month),
    check (lower(billing_month) = date_trunc('month', lower(billing_month))::date
           and upper(billing_month) = (lower(billing_month) + interval '1 month')::date)
);

-- A line table instead of invoice_id on ledger_entry: setting it later would be an update to the ledger (I9).
create table invoice_line (
    invoice_id  bigint not null references invoice,
    entry_id    bigint not null unique references ledger_entry,
    primary key (invoice_id, entry_id)
);


-- 5. Volume (D1, D2) ------------------------------------------------------------------------

-- Token prices per million, per model. A model without a price can't be served, so it can't go unbilled.
create table inference_price (
    model            text primary key,
    input_per_mtok   numeric(10,4) not null check (input_per_mtok >= 0),
    output_per_mtok  numeric(10,4) not null check (output_per_mtok >= 0)
);

create table inference_event (
    event_id       bigint generated always as identity,
    event_ts       timestamptz not null,
    server_id      text not null references server,
    customer_id    bigint not null references party,
    model          text not null references inference_price,
    input_tokens   int not null check (input_tokens >= 0),
    output_tokens  int not null check (output_tokens >= 0),
    latency_ms     int not null check (latency_ms >= 0),
    primary key (event_ts, event_id)               -- the partition key must be in the PK
) partition by range (event_ts);
create table inference_event_default partition of inference_event default;   -- strays outside the daily partitions

-- One partition per UTC day in [from_day, to_day), named inference_event_YYYYMMDD. Safe to rerun:
-- days that already have a partition are skipped. Returns the number created.
create function create_inference_partitions(from_day date, to_day date) returns int language plpgsql as $$
declare
    d        date;
    created  int := 0;
begin
    for d in select generate_series(from_day, to_day - 1, interval '1 day')::date loop
        if to_regclass(format('inference_event_%s', to_char(d, 'YYYYMMDD'))) is null then
            execute format('create table %I partition of inference_event for values from (%L) to (%L)',
                           'inference_event_' || to_char(d, 'YYYYMMDD'),
                           d::timestamp at time zone 'UTC', (d + 1)::timestamp at time zone 'UTC');
            created := created + 1;
        end if;
    end loop;
    return created;
end $$;
-- Limit: "inference runs only on Platform capacity" is not checked per row (millions of rows);
-- it is batch check I14 (sql/checks/batch_checks.sql): every event falls inside a level-1 Platform capacity lease.

-- A customer's inference charge for the tokens in p: tokens at inference_price per million, rounded to
-- 4 places. The one formula settle_inference() posts and archive_inference_day() checks against
-- (fct_inference_hour carries it unrounded in the warehouse). Bounds, not @>, so partitions prune.
create function inference_charge(p_customer bigint, p tstzrange) returns numeric language sql stable as $$
    select round(sum(e.input_tokens * pr.input_per_mtok + e.output_tokens * pr.output_per_mtok) / 1000000, 4)
    from inference_event e join inference_price pr using (model)
    where e.customer_id = p_customer and e.event_ts >= lower(p) and e.event_ts < upper(p)
$$;

-- What left Postgres for the lake: one row per archived UTC day, with the totals the export was
-- verified against and where it went. Append-only (trigger below).
create table inference_archive (
    day            date primary key,
    row_count      bigint not null check (row_count >= 0),
    input_tokens   bigint not null check (input_tokens >= 0),
    output_tokens  bigint not null check (output_tokens >= 0),
    s3_key         text not null,
    archived_at    timestamptz not null default now()
);

-- Drop a closed day's partition once its export is safe in S3. The archive job (gpu_data.archive)
-- exports, verifies and uploads; this decides whether the day may go, so a bug in the job fails here
-- instead of losing a day. In one transaction: refuse unless the partition's totals equal the verified
-- export, every customer with a non-zero charge that day (inference_charge()) is settled for it (settle_inference() posts
-- nothing for a charge that rounds to 0), and the default partition is empty; then write the manifest
-- row, DETACH and DROP. Plain DETACH: CONCURRENTLY is refused while a default partition exists and
-- can't run in a transaction block. The day is a UTC day whatever the session's time zone.
-- Returns the number of rows archived.
create function archive_inference_day(p_day date, p_rows bigint, p_input_tokens bigint, p_output_tokens bigint,
                                      p_s3_key text) returns bigint language plpgsql as $$
declare
    part        text := 'inference_event_' || to_char(p_day, 'YYYYMMDD');
    lo          timestamptz := p_day::timestamp at time zone 'UTC';
    hi          timestamptz := (p_day + 1)::timestamp at time zone 'UTC';
    n           bigint;
    inp         bigint;
    outp        bigint;
    unsettled   bigint;
begin
    if exists (select 1 from inference_archive where day = p_day) then
        raise exception 'archive: % is already archived', p_day;
    end if;
    if not exists (select 1 from pg_inherits
                   where inhrelid = to_regclass(part) and inhparent = 'inference_event'::regclass) then
        raise exception 'archive: % has no partition (%)', p_day, part;
    end if;
    if exists (select 1 from inference_event_default) then
        raise exception 'archive: the default partition has rows; find out why before archiving';
    end if;

    -- No insert may land between the totals and the drop. DETACH needs ACCESS EXCLUSIVE on the parent,
    -- so take it first: a concurrent insert then waits instead of deadlocking on a lock upgrade, and a
    -- long transaction on the table makes this fail after 5 s instead of queueing every insert behind it.
    -- Limit: blocks reads of inference_event for the length of one day's checks (well under a second
    -- here); a per-day job off-peak is fine, DETACH CONCURRENTLY needs dropping the default partition.
    perform set_config('lock_timeout', '5s', true);
    lock table inference_event in access exclusive mode;

    select count(*), coalesce(sum(input_tokens), 0), coalesce(sum(output_tokens), 0) into n, inp, outp
    from inference_event where event_ts >= lo and event_ts < hi;
    if (n, inp, outp) <> (p_rows, p_input_tokens, p_output_tokens) then
        raise exception 'archive: % totals differ: the partition has % rows, % input and % output tokens; the export has %, %, %',
            p_day, n, inp, outp, p_rows, p_input_tokens, p_output_tokens;
    end if;

    -- Limit: the rounds-to-0 exemption is per day, which is safe while inference settles per day; if
    -- settlement ever spans days, a day exempt on its own could be dropped before its period is billed.
    -- materialized: otherwise the planner pushes the filter into the distinct and calls inference_charge()
    -- once per event row instead of once per customer (minutes, not milliseconds, on a real day)
    with c as materialized (select distinct customer_id from inference_event where event_ts >= lo and event_ts < hi)
    select c.customer_id into unsettled
    from c
    where inference_charge(c.customer_id, tstzrange(lo, hi)) <> 0
      and not exists (select 1 from settlement s
                      where s.settlement_type = 'inference' and s.kind = 'charge'
                        and s.customer_id = c.customer_id and s.settled_period @> tstzrange(lo, hi))
    order by c.customer_id
    limit 1;
    if found then
        raise exception 'archive: customer % has inference events on % but no settlement for that day', unsettled, p_day;
    end if;

    insert into inference_archive (day, row_count, input_tokens, output_tokens, s3_key)
    values (p_day, n, inp, outp, p_s3_key);
    execute format('alter table inference_event detach partition %I', part);
    execute format('drop table %I', part);
    return n;
end $$;


-- 6. Triggers -------------------------------------------------------------------------------

create function forbid_change() returns trigger language plpgsql as $$
begin
    raise exception 'append-only: % rows cannot be updated or deleted', tg_table_name;
end $$;

-- I9 for the ledger; the same rule keeps the event log and settlements immutable.
-- The app role gets insert and select only.
create trigger ledger_entry_append_only before update or delete on ledger_entry
    for each row execute function forbid_change();
create trigger ledger_entry_no_truncate before truncate on ledger_entry
    for each statement execute function forbid_change();
create trigger settlement_append_only before update or delete on settlement
    for each row execute function forbid_change();
create trigger hardware_event_append_only before update or delete on hardware_event
    for each row execute function forbid_change();
create trigger invoice_line_append_only before update or delete on invoice_line
    for each row execute function forbid_change();
create trigger inference_archive_append_only before update or delete on inference_archive
    for each row execute function forbid_change();


-- I7, and I8 from the hardware side.
create function hardware_event_guard() returns trigger language plpgsql as $$
declare
    cur_state  text;
    cur_ts     timestamptz;
    req        text;
begin
    -- Limit: one lock per server serializes its events; fine at prototype volume
    perform pg_advisory_xact_lock(hashtext(new.server_id));

    select to_state, event_ts into cur_state, cur_ts
    from hardware_event where server_id = new.server_id
    order by event_ts desc limit 1;

    if new.from_state <> coalesce(cur_state, 'none') then
        raise exception 'I7: server % is %, not %', new.server_id, coalesce(cur_state, 'none'), new.from_state;
    end if;
    if new.event_ts <= cur_ts then
        raise exception 'I7: event at % is not after the latest event at %', new.event_ts, cur_ts;
    end if;

    select reason_required into req
    from allowed_transition where from_state = new.from_state and to_state = new.to_state;
    if req is not null and new.reason <> req then
        raise exception 'I7: % -> % requires reason %', new.from_state, new.to_state, req;
    end if;
    if new.to_state = 'decommissioned' and new.from_state = 'maintenance'
       and new.reason not in ('manual', 'contract_end') then
        raise exception 'I7: decommission from maintenance is manual or contract_end, not %', new.reason;
    end if;

    if new.to_state = 'decommissioned' and exists (
        select 1 from lease
        where server_id = new.server_id and status <> 'cancelled' and upper(period) > new.event_ts) then
        raise exception 'I8: server % has a lease running past %; end it first', new.server_id, new.event_ts;
    end if;
    return new;
end $$;

create trigger hardware_event_guard before insert on hardware_event
    for each row execute function hardware_event_guard();


-- Listing: who may list (I3 from the listing side), the window fits the holder's lease (I2), status moves.
create function listing_guard() returns trigger language plpgsql as $$
declare
    plat  bigint;
    h     lease;
begin
    if tg_op = 'UPDATE' then
        if old.status <> new.status and not (old.status = 'open' and new.status in ('taken', 'withdrawn', 'expired')) then
            raise exception 'listing %: % -> % is not allowed', new.listing_id, old.status, new.status;
        end if;
        if (new.server_id, new.holder_id, new.holder_lease_id, new.offer_period, new.lease_type,
            new.all_or_nothing, new.price_per_min)
           is distinct from
           (old.server_id, old.holder_id, old.holder_lease_id, old.offer_period, old.lease_type,
            old.all_or_nothing, old.price_per_min) then
            raise exception 'listing %: only status and expires_at can change', new.listing_id;
        end if;
        return new;
    end if;

    if new.status <> 'open' then
        raise exception 'listing: a new listing starts open';
    end if;
    select party_id into plat from party where party_type = 'platform';

    if new.holder_lease_id is null then
        if new.holder_id <> plat then
            raise exception 'listing: only the Platform lists without holding a lease';
        end if;
    else
        select * into h from lease where lease_id = new.holder_lease_id;
        if h.lessee_id <> new.holder_id then
            raise exception 'listing: party % does not hold lease %', new.holder_id, new.holder_lease_id;
        end if;
        if h.lease_type <> 'fixed' or h.level <> 1 then
            raise exception 'I3: only a fixed primary lease can be re-listed (lease % is % at level %)',
                h.lease_id, h.lease_type, h.level;
        end if;
        if h.status not in ('pending_handover', 'active') then
            raise exception 'listing: lease % is %', h.lease_id, h.status;
        end if;
        if not (new.offer_period <@ h.period) then
            raise exception 'I2: listing window % is outside the holder''s lease %', new.offer_period, h.period;
        end if;
    end if;
    return new;
end $$;

create trigger listing_guard before insert or update on listing
    for each row execute function listing_guard();


-- Lease: I2, I3, I4, I6 (lease side), I8, I13, and the lease state machine.
create function lease_guard() returns trigger language plpgsql as $$
declare
    plat     bigint;
    term     tstzrange;
    p        lease;
    l        listing;
    pi       payment_instrument;
begin
    select party_id into plat from party where party_type = 'platform';
    select sc.term into term
    from server s join supply_contract sc using (contract_id)
    where s.server_id = new.server_id;

    -- I2: inside the supply contract
    if not (new.period <@ term) then
        raise exception 'I2: lease period % is outside contract term %', new.period, term;
    end if;

    -- I3: who grants at each level; I2: inside the parent
    if new.level = 1 and new.lessor_id <> plat then
        raise exception 'I3: a primary lease is granted by the Platform';
    end if;
    if new.level = 2 and new.parent_lease_id is not null then   -- a null parent fails i3_level_matches_parent
        select * into p from lease where lease_id = new.parent_lease_id;
        if p.lease_type <> 'fixed' or p.level <> 1 then
            raise exception 'I3: only a fixed primary lease can be re-leased (lease % is % at level %)',
                p.lease_id, p.lease_type, p.level;
        end if;
        if new.lessor_id <> p.lessee_id then
            raise exception 'I3: a re-lease is granted by the parent''s lessee (party %)', p.lessee_id;
        end if;
        if not (new.period <@ p.period) then
            raise exception 'I2: re-lease period % is outside parent lease period %', new.period, p.period;
        end if;
    end if;

    -- I8: no lease on a decommissioned server
    if new.status <> 'cancelled' and exists (
        select 1 from hardware_event e
        where e.server_id = new.server_id and e.to_state = 'decommissioned' and e.event_ts < upper(new.period)) then
        raise exception 'I8: server % is decommissioned before %', new.server_id, upper(new.period);
    end if;

    if tg_op = 'UPDATE' then
        if old.status <> new.status and (old.status, new.status) not in (
            ('pending_handover', 'active'), ('pending_handover', 'cancelled'), ('active', 'ended')) then
            raise exception 'lease %: % -> % is not allowed', new.lease_id, old.status, new.status;
        end if;
        if (new.server_id, new.lessor_id, new.lessee_id, new.parent_lease_id, new.listing_id,
            new.payment_instrument_id, new.level, new.lease_type, new.price_per_min, new.take_rate)
           is distinct from
           (old.server_id, old.lessor_id, old.lessee_id, old.parent_lease_id, old.listing_id,
            old.payment_instrument_id, old.level, old.lease_type, old.price_per_min, old.take_rate) then
            raise exception 'lease %: only status, end_reason, recall_notice_at and the period end can change', new.lease_id;
        end if;
        if lower(new.period) <> lower(old.period) or not (new.period <@ old.period) then
            raise exception 'lease %: a period can only be shortened at its end', new.lease_id;
        end if;
        -- I2 from the parent's side: a re-lease can't outlive its parent
        if exists (select 1 from lease c
                   where c.parent_lease_id = new.lease_id and c.status <> 'cancelled'
                     and not (c.period <@ new.period)) then
            raise exception 'I2: lease % has a re-lease that would outlive %', new.lease_id, new.period;
        end if;
        -- I6 from the lease side: revoke access before the lease ends
        if new.status in ('ended', 'cancelled') and exists (
            select 1 from access_grant g
            where g.lease_id = new.lease_id and (g.revoked_at is null or g.revoked_at > upper(new.period))) then
            raise exception 'I6: revoke access on lease % before it ends', new.lease_id;
        end if;
        return new;
    end if;

    -- insert only
    if new.status <> 'pending_handover' then
        raise exception 'lease: a new lease starts pending_handover';
    end if;

    -- I4: the lease fits its listing and matches its terms
    if new.listing_id is not null then
        select * into l from listing where listing_id = new.listing_id;
        if l.status <> 'open' then
            raise exception 'I4: listing % is %', l.listing_id, l.status;
        end if;
        if not (new.period <@ l.offer_period) then
            raise exception 'I4: lease period % is outside listing window %', new.period, l.offer_period;
        end if;
        if l.all_or_nothing and new.period <> l.offer_period then
            raise exception 'I4: listing % is all-or-nothing; the lease must cover %', l.listing_id, l.offer_period;
        end if;
        if new.lessor_id <> l.holder_id or new.lease_type <> l.lease_type
           or new.parent_lease_id is distinct from l.holder_lease_id then
            raise exception 'I4: lease terms do not match listing %', l.listing_id;
        end if;
    end if;

    -- I13: a valid payment instrument of the lessee, at creation only (the Platform's capacity lease needs none)
    if new.lessee_id <> plat then
        select * into pi from payment_instrument where instrument_id = new.payment_instrument_id;
        if pi.instrument_id is null or pi.party_id <> new.lessee_id
           or pi.valid_from > now() or pi.valid_to <= now() then
            raise exception 'I13: lease needs a payment instrument of party % valid now', new.lessee_id;
        end if;
    end if;
    return new;
end $$;

create trigger lease_guard before insert or update on lease
    for each row execute function lease_guard();

create function lease_takes_listing() returns trigger language plpgsql as $$
begin
    update listing set status = 'taken' where listing_id = new.listing_id;
    return null;
end $$;

create trigger lease_takes_listing after insert on lease
    for each row when (new.listing_id is not null) execute function lease_takes_listing();


-- Access grant: I5 and I6.
create function access_grant_guard() returns trigger language plpgsql as $$
declare
    l     lease;
    prev  access_grant;
    s     hardware_event;
begin
    if tg_op = 'UPDATE' then
        if old.revoked_at is not null
           or (new.lease_id, new.server_id, new.scrub_event_id, new.granted_at)
              is distinct from (old.lease_id, old.server_id, old.scrub_event_id, old.granted_at) then
            raise exception 'access_grant %: only revoked_at can be set, once', new.grant_id;
        end if;
    end if;

    -- I6: access lies inside the lease
    select * into l from lease where lease_id = new.lease_id;
    if tg_op = 'INSERT' and l.status not in ('pending_handover', 'active') then
        raise exception 'I6: lease % is %', l.lease_id, l.status;
    end if;
    if not (new.granted_at <@ l.period) or new.revoked_at > upper(l.period) then
        raise exception 'I6: access from % to % is outside lease period %', new.granted_at, new.revoked_at, l.period;
    end if;

    -- I5: after a previous holder, a completed scrub sits between its revoke and this grant
    if tg_op = 'INSERT' then
        select * into prev from access_grant
        where server_id = new.server_id and granted_at < new.granted_at
        order by granted_at desc limit 1;
        if prev.grant_id is not null then
            if prev.revoked_at is null or prev.revoked_at > new.granted_at then
                raise exception 'I5: access grant % on % is not revoked', prev.grant_id, new.server_id;
            end if;
            select * into s from hardware_event where event_id = new.scrub_event_id;
            if s.event_id is null or s.server_id <> new.server_id
               or s.from_state <> 'scrubbing' or s.to_state <> 'in_service'
               or s.event_ts < prev.revoked_at or s.event_ts > new.granted_at then
                raise exception 'I5: no completed scrub on % between revoke at % and grant at %',
                    new.server_id, prev.revoked_at, new.granted_at;
            end if;
        end if;
    end if;
    return new;
end $$;

create trigger access_grant_guard before insert or update on access_grant
    for each row execute function access_grant_guard();


-- Settlement: a lease settlement lies inside its lease.
create function settlement_guard() returns trigger language plpgsql as $$
declare
    l  lease;
begin
    if new.settlement_type = 'lease' then
        select * into l from lease where lease_id = new.lease_id;
        if l.status not in ('active', 'ended') then
            raise exception 'settlement: lease % is %', l.lease_id, l.status;
        end if;
        if not (new.settled_period <@ l.period) then
            raise exception 'settlement: period % is outside lease period %', new.settled_period, l.period;
        end if;
        if new.billable_minutes is null
           or new.billable_minutes > extract(epoch from upper(new.settled_period) - lower(new.settled_period)) / 60 then
            raise exception 'settlement: billable_minutes must be set and fit the period';
        end if;
    end if;
    return new;
end $$;

create trigger settlement_guard before insert on settlement
    for each row execute function settlement_guard();


-- Ledger rows: legs fit their settlement, signs follow its kind, reversals negate exactly (I9).
create function ledger_entry_guard() returns trigger language plpgsql as $$
declare
    s         settlement;
    l         lease;
    plat      bigint;
    supplier  bigint;
    orig      ledger_entry;
begin
    select * into s from settlement where settlement_id = new.settlement_id;
    select party_id into plat from party where party_type = 'platform';

    if new.reverses_entry_id is not null then
        select * into orig from ledger_entry where entry_id = new.reverses_entry_id;
        if orig.settlement_id <> new.settlement_id or orig.entry_type <> new.entry_type
           or orig.party_id <> new.party_id or new.amount <> -orig.amount then
            raise exception 'I9: a reversal must negate entry % exactly, in its settlement', new.reverses_entry_id;
        end if;
    elsif s.settlement_type = 'supply' then
        if (new.party_id = plat) <> (new.amount < 0) then
            raise exception 'ledger: a supply payment is the Platform negative, the supplier positive';
        end if;
    elsif (s.kind = 'charge') <> (new.amount > 0) then
        raise exception 'ledger: % settlements post % amounts', s.kind,
            case s.kind when 'charge' then 'positive' else 'negative' end;
    end if;

    if s.settlement_type = 'lease' then
        select * into l from lease where lease_id = s.lease_id;
        if not ((new.entry_type = 'charge'        and new.party_id = l.lessee_id)
             or (new.entry_type = 'lessor_credit' and new.party_id = l.lessor_id)
             or (new.entry_type = 'take'          and new.party_id = plat)) then
            raise exception 'ledger: % to party % does not fit lease %', new.entry_type, new.party_id, l.lease_id;
        end if;
    elsif s.settlement_type = 'inference' then
        if not ((new.entry_type = 'charge' and new.party_id = s.customer_id)
             or (new.entry_type = 'take'   and new.party_id = plat)) then
            raise exception 'ledger: % to party % does not fit an inference settlement', new.entry_type, new.party_id;
        end if;
    else
        select supplier_id into supplier from supply_contract where contract_id = s.contract_id;
        if new.entry_type <> 'supply_payment' or new.party_id not in (plat, supplier) then
            raise exception 'ledger: a supply settlement posts supply_payment between the Platform and supplier %', supplier;
        end if;
    end if;
    return new;
end $$;

create trigger ledger_entry_guard before insert on ledger_entry
    for each row execute function ledger_entry_guard();


-- I10 and I12, checked at commit: a settlement's legs arrive in several inserts.
create function settlement_balances() returns trigger language plpgsql as $$
declare
    s         settlement;
    lhs       numeric;
    rhs       numeric;
    refunded  numeric;
    charged   numeric;
begin
    select * into s from settlement where settlement_id = new.settlement_id;

    if s.settlement_type = 'supply' then
        select sum(amount) into lhs from ledger_entry where settlement_id = s.settlement_id;
        if lhs <> 0 then
            raise exception 'I10: supply settlement % nets to %, not 0', s.settlement_id, lhs;
        end if;
    else
        select coalesce(sum(amount) filter (where entry_type = 'charge'), 0),
               coalesce(sum(amount) filter (where entry_type in ('lessor_credit', 'take')), 0)
        into lhs, rhs
        from ledger_entry where settlement_id = s.settlement_id;
        if lhs <> rhs then
            raise exception 'I10: settlement % does not balance: charge % vs lessor credit + take %',
                s.settlement_id, lhs, rhs;
        end if;
    end if;

    -- I12: refunds can't exceed charges for the same lease and period
    if s.settlement_type = 'lease' and s.kind = 'refund' then
        select coalesce(-sum(e.amount) filter (where st.kind = 'refund'), 0),
               coalesce( sum(e.amount) filter (where st.kind = 'charge'), 0)
        into refunded, charged
        from ledger_entry e join settlement st using (settlement_id)
        where st.lease_id = s.lease_id and e.entry_type = 'charge'
          and st.settled_period && s.settled_period;
        if refunded > charged then
            raise exception 'I12: refunds % exceed charges % on lease % around %',
                refunded, charged, s.lease_id, s.settled_period;
        end if;
    end if;
    return null;
end $$;

create constraint trigger i10_settlement_balances after insert on ledger_entry
    deferrable initially deferred
    for each row execute function settlement_balances();


-- 7. Settlement -----------------------------------------------------------------------------
-- The database that guards the money also computes it. Billable minutes are lease minutes
-- minus out-of-service minutes: any hardware state but in_service or scrubbing, and the time before
-- a server's first event. A scrub inside a lease is billable to its holder. sql/tests/settlement.sql
-- is the contract; sql/checks/batch_checks.sql (B1) recomputes the same minutes independently.

-- The out-of-service windows of a server inside p.
create function out_of_service(p_server text, p tstzrange) returns setof tstzrange language sql stable as $$
    select w from (
        select tstzrange(event_ts, lead(event_ts) over (order by event_ts)) * p as w, to_state
        from hardware_event where server_id = p_server
    ) h
    where to_state not in ('in_service', 'scrubbing') and not isempty(w)
    union all
    select tstzrange(lower(p), least(upper(p), coalesce(min(event_ts), upper(p))))   -- not delivered yet
    from hardware_event where server_id = p_server
    having coalesce(min(event_ts), upper(p)) > lower(p)
$$;

create function range_minutes(r tstzrange) returns numeric language sql immutable as $$
    select coalesce(extract(epoch from upper(r) - lower(r)) / 60, 0)
$$;

-- Post a lease settlement's legs: the charge to the lessee, the lessor's credit and the Platform's
-- take (a re-lease only). Signs follow the amount: negative for a refund.
-- One insert for all legs, so I10 also holds when constraints are checked immediately.
create function post_lease_legs(p_settlement bigint, l lease, p_charge numeric) returns void language sql as $$
    insert into ledger_entry (settlement_id, party_id, entry_type, amount)
    select p_settlement, party_id, entry_type, amount
    from (values (l.lessee_id, 'charge', p_charge),
                 (l.lessor_id, 'lessor_credit', round(p_charge * (1 - l.take_rate), 4)),
                 ((select party_id from party where party_type = 'platform'), 'take',
                  p_charge - round(p_charge * (1 - l.take_rate), 4))) v(party_id, entry_type, amount)
    where amount <> 0
$$;

-- Charge a lease for the part of p inside its period. Fixed leases are settled per day in advance,
-- spot leases once in arrears; the arithmetic is the same, only the timing differs. Returns the
-- settlement, or null when there is nothing to charge (a price-0 capacity lease, or no billable minutes).
create function settle_lease(p_lease bigint, p tstzrange) returns bigint language plpgsql as $$
declare
    l         lease;
    span      tstzrange;
    billable  numeric;
    sid       bigint;
begin
    select * into strict l from lease where lease_id = p_lease;
    span := p * l.period;
    if isempty(span) then
        raise exception 'settle_lease: % is outside lease % (%)', p, p_lease, l.period;
    end if;
    if l.price_per_min = 0 then
        return null;
    end if;
    billable := range_minutes(span) - coalesce((select sum(range_minutes(w)) from out_of_service(l.server_id, span) w), 0);
    if billable <= 0 then
        return null;
    end if;
    insert into settlement (settlement_type, kind, lease_id, settled_period, billable_minutes)
    values ('lease', 'charge', p_lease, span, billable) returning settlement_id into sid;
    perform post_lease_legs(sid, l, round(billable * l.price_per_min, 4));
    return sid;
end $$;

-- Refund the minutes inside p that were charged but turned out to be out of service: for each charge
-- settlement, what it billed (less refunds so far) beyond what the hardware now allows. One refund
-- settlement per out-of-service window, at the lease price with the same split, negative. Returns the
-- last refund, or null when nothing is owed.
create function refund_lease(p_lease bigint, p tstzrange) returns bigint language plpgsql as $$
declare
    l       lease;
    c       settlement;
    w       tstzrange;
    excess  numeric;
    m       numeric;
    sid     bigint;
begin
    select * into strict l from lease where lease_id = p_lease;
    for c in select * from settlement
             where lease_id = p_lease and kind = 'charge' and settled_period && p
             order by settled_period loop
        excess := c.billable_minutes
                  - coalesce((select sum(r.billable_minutes) from settlement r
                              where r.lease_id = p_lease and r.kind = 'refund' and r.settled_period <@ c.settled_period), 0)
                  - (range_minutes(c.settled_period)
                     - coalesce((select sum(range_minutes(x)) from out_of_service(l.server_id, c.settled_period) x), 0));
        for w in select x from out_of_service(l.server_id, c.settled_period * p) x order by lower(x) loop
            exit when excess <= 0;
            m := least(range_minutes(w), excess);
            insert into settlement (settlement_type, kind, lease_id, settled_period, billable_minutes)
            values ('lease', 'refund', p_lease, w, m) returning settlement_id into sid;
            perform post_lease_legs(sid, l, -round(m * l.price_per_min, 4));
            excess := excess - m;
        end loop;
    end loop;
    return sid;
end $$;

-- Charge an inference customer for the tokens in p at inference_price; the Platform's take is the
-- whole charge. Returns the settlement, or null when the customer has no billable tokens in p.
create function settle_inference(p_customer bigint, p tstzrange) returns bigint language plpgsql as $$
declare
    charge  numeric;
    plat    bigint;
    sid     bigint;
begin
    charge := inference_charge(p_customer, p);
    if coalesce(charge, 0) = 0 then
        return null;
    end if;
    select party_id into plat from party where party_type = 'platform';
    insert into settlement (settlement_type, kind, customer_id, settled_period)
    values ('inference', 'charge', p_customer, p) returning settlement_id into sid;
    insert into ledger_entry (settlement_id, party_id, entry_type, amount) values
        (sid, p_customer, 'charge', charge), (sid, plat, 'take', charge);
    return sid;
end $$;
