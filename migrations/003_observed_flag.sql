-- Migration 003 — separate observations from predictions
--
-- The VBB feed republishes each trip's entire remaining schedule, reaching a
-- median of ~12h and up to ~24h into the future. Those far-future rows are
-- schedule echoes, not measurements: 87% of a single snapshot is unresolved
-- prediction, and including them drags the p95 delay to 0 and makes every
-- route look perfectly reliable.
--
-- is_observed marks rows whose arrival time had already passed as of the feed
-- timestamp that produced them. Reliability metrics MUST filter on it.
-- Measured on one snapshot: p95 delay is 0s over all rows, 180s over observed
-- rows only.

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

    ((se.start_date::date + st.arrival_time::interval)
        AT TIME ZONE 'Europe/Berlin')                AS scheduled_arrival,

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

    (st.trip_id IS NOT NULL)                         AS joined_to_static,

    -- TRUE  = the vehicle had already reached this stop, so the delay is a
    --         measurement.
    -- FALSE = still a forecast at the last time we saw this row. Occurs when
    --         the scraper was not running when the trip actually ran.
    (se.arrival_time IS NOT NULL
     AND se.arrival_time <= se.recorded_at)          AS is_observed

FROM stop_events se
LEFT JOIN stop_times st
       ON st.trip_id       = se.trip_id
      AND st.stop_id       = se.stop_id
      AND st.stop_sequence = se.stop_sequence
WHERE se.schedule_relationship = 0;

-- Metrics surface: this is what BTI/EWT/TSR should be built on.
CREATE OR REPLACE VIEW v_observations AS
SELECT * FROM v_stop_events_clean
WHERE is_observed AND delay_source <> 'unknown';
