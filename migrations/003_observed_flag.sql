-- Migration 003: separate observations from predictions.
--
-- The feed republishes each trip's remaining schedule up to a day ahead.
-- is_observed marks rows whose arrival time had passed when they were
-- recorded; metrics must filter on it.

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

    -- TRUE: the vehicle had reached this stop. FALSE: still a forecast when
    -- the row was last seen.
    (se.arrival_time IS NOT NULL
     AND se.arrival_time <= se.recorded_at)          AS is_observed

FROM stop_events se
LEFT JOIN stop_times st
       ON st.trip_id       = se.trip_id
      AND st.stop_id       = se.stop_id
      AND st.stop_sequence = se.stop_sequence
WHERE se.schedule_relationship = 0;

-- The surface the metrics are built on.
CREATE OR REPLACE VIEW v_observations AS
SELECT * FROM v_stop_events_clean
WHERE is_observed AND delay_source <> 'unknown';
