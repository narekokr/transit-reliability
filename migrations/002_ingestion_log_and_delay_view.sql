-- Migration 002 — forward data correctness
--
-- 1. ingestion_runs: one row per poll. Without it there is no way to tell
--    "no vehicles were late" from "the scraper was down", which makes the
--    API-uptime and observation-completeness parts of the data quality
--    scorecard uncomputable after the fact.
-- 2. v_stop_events_clean: the canonical read surface. It excludes stops the
--    feed marked SKIPPED/NO_DATA, and fills in the ~76% of delays the feed
--    omits by differencing the absolute arrival timestamp against the static
--    schedule, tagging each value with its provenance.

CREATE TABLE IF NOT EXISTS ingestion_runs (
    id              BIGSERIAL PRIMARY KEY,
    city            TEXT NOT NULL,
    started_at      TIMESTAMPTZ NOT NULL,
    finished_at     TIMESTAMPTZ,
    feed_timestamp  TIMESTAMPTZ,     -- header ts, to measure feed staleness
    http_status     INTEGER,
    ok              BOOLEAN NOT NULL,
    error           TEXT,
    entity_count    INTEGER,         -- trip_updates in the feed
    rows_parsed     INTEGER,
    rows_written    INTEGER,         -- after collapsing intra-feed duplicates
    fetch_ms        INTEGER,
    parse_ms        INTEGER,
    write_ms        INTEGER
);

CREATE INDEX IF NOT EXISTS idx_ingestion_runs_city_time
    ON ingestion_runs (city, started_at DESC);

-- stop_times PK is (trip_id, stop_sequence); the enrichment join also filters
-- on stop_id, so give it a covering index to keep the view cheap.
CREATE INDEX IF NOT EXISTS idx_stop_times_lookup
    ON stop_times (trip_id, stop_id, stop_sequence);

CREATE OR REPLACE VIEW v_stop_events_clean AS
SELECT
    se.id,
    se.city,
    se.trip_id,
    se.route_id,
    se.stop_id,
    se.stop_sequence,
    se.start_date,
    se.arrival_time,
    se.departure_time,
    se.recorded_at,

    -- scheduled arrival, rebuilt from the static feed. arrival_time may exceed
    -- 24:00:00 for trips running past midnight; casting to interval and adding
    -- it to the service date handles that correctly.
    ((se.start_date::date + st.arrival_time::interval)
        AT TIME ZONE 'Europe/Berlin')                AS scheduled_arrival,

    -- canonical delay: trust the feed when it reports one, otherwise derive.
    -- Derived values agree exactly with the feed on 84% of rows where both
    -- exist, and fall within 60s on 100% of them.
    COALESCE(
        se.arrival_delay,
        EXTRACT(EPOCH FROM (se.arrival_time
            - ((se.start_date::date + st.arrival_time::interval)
                AT TIME ZONE 'Europe/Berlin')))::int
    )                                                AS delay_seconds,

    CASE
        WHEN se.arrival_delay IS NOT NULL           THEN 'feed'
        WHEN st.trip_id IS NOT NULL
         AND se.arrival_time IS NOT NULL            THEN 'derived'
        ELSE 'unknown'
    END                                              AS delay_source,

    (st.trip_id IS NOT NULL)                         AS joined_to_static

FROM stop_events se
LEFT JOIN stop_times st
       ON st.trip_id       = se.trip_id
      AND st.stop_id       = se.stop_id
      AND st.stop_sequence = se.stop_sequence
-- 0 = SCHEDULED. 1 = SKIPPED is a cancellation, not a late arrival; 2 = NO_DATA
-- carries no prediction. Both would bias every reliability metric toward
-- "on time" if left in. NULL means the row predates migration 001.
WHERE se.schedule_relationship = 0;
