-- Table for the incremental transfer counts.
CREATE TABLE IF NOT EXISTS transfer_counts (
    city                text NOT NULL,
    generating_route_id text NOT NULL,
    generating_stop_id  text NOT NULL,
    receiving_route_id  text NOT NULL,
    receiving_stop_id   text NOT NULL,
    walk_m              double precision,
    walk_seconds        integer,
    -- A row normally covers one day.
    period_start        date NOT NULL,
    period_end          date NOT NULL,
    hour_of_day         integer,
    service_days        integer NOT NULL,
    evaluated           bigint NOT NULL,
    made                bigint NOT NULL,
    missed              bigint NOT NULL,
    penalty_sum_s       numeric,
    slack_sum_s         numeric,
    computed_at         timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_transfer_counts
    ON transfer_counts (city, generating_route_id, generating_stop_id,
                        receiving_route_id, receiving_stop_id,
                        period_start, hour_of_day)
    NULLS NOT DISTINCT;
CREATE INDEX IF NOT EXISTS idx_transfer_counts_period
    ON transfer_counts (period_end);
