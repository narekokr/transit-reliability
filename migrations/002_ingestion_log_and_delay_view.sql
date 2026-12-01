-- Migration 002
-- 1. ingestion_runs: one row per poll, so "nothing was late" can be told from
--    "the scraper was down".
-- 2. v_stop_events_clean: the read surface. Excludes SKIPPED/NO_DATA stops and
--    derives a delay from the static schedule where the feed omits one,
--    tagging each value with its provenance.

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

-- The enrichment join also filters on stop_id, which the primary key
-- (trip_id, stop_sequence) does not cover.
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

    -- Scheduled arrival. Cast to interval because GTFS times run past 24:00:00.
    ((se.start_date::date + st.arrival_time::interval)
        AT TIME ZONE 'Europe/Berlin')                AS scheduled_arrival,

    -- Delay: the feed's value when present, otherwise derived.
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
-- 0 = SCHEDULED, 1 = SKIPPED, 2 = NO_DATA. NULL predates migration 001.
WHERE se.schedule_relationship = 0;
