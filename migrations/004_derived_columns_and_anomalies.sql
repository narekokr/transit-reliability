-- Migration 004: derived columns (Wu et al.)
--
--   running time  R = arrival here - departure from the previous stop
--   dwell time    W = departure here - arrival here
--
-- Monotonicity violations are flagged, not nulled, so the anomaly rate stays
-- measurable.

-- Dropped, because CREATE OR REPLACE cannot change a view's column list.
DROP VIEW IF EXISTS v_trip_segments;

CREATE VIEW v_trip_segments AS
WITH ordered AS (
    SELECT
        o.trip_id, o.route_id, o.city, o.start_date,
        o.stop_id, o.stop_sequence,
        o.arrival_time, o.departure_time, o.recorded_at,
        o.scheduled_arrival, o.delay_seconds, o.delay_source,
        LAG(o.stop_id)        OVER w AS prev_stop_id,
        LAG(o.stop_sequence)  OVER w AS prev_stop_sequence,
        LAG(o.departure_time) OVER w AS prev_departure_time
    FROM v_observations o
    -- Rows without a sequence cannot be ordered within the trip.
    WHERE o.stop_sequence IS NOT NULL
    WINDOW w AS (PARTITION BY o.trip_id, o.start_date ORDER BY o.stop_sequence)
)
SELECT
    trip_id, route_id, city, start_date,
    stop_id, stop_sequence, prev_stop_id, prev_stop_sequence,
    arrival_time, departure_time, recorded_at, scheduled_arrival,
    delay_seconds, delay_source,

    departure_time - arrival_time AS dwell_time,

    -- Only consecutive stop_sequence values form a segment; otherwise LAG
    -- would span a stop the scraper missed.
    CASE WHEN prev_stop_sequence = stop_sequence - 1
         THEN arrival_time - prev_departure_time END AS running_time,

    (prev_stop_sequence = stop_sequence - 1) AS is_adjacent,

    -- Monotonicity violations.
    (departure_time < arrival_time)                                   AS anomaly_dwell_negative,
    (prev_stop_sequence = stop_sequence - 1
     AND arrival_time < prev_departure_time)                          AS anomaly_running_negative
FROM ordered;


-- Scheduled headways from static GTFS, weekday services only. Used to decide
-- where excess wait time is defined (headway <= 10 min).

CREATE MATERIALIZED VIEW IF NOT EXISTS mv_route_stop_headways AS
WITH weekday_dep AS (
    SELECT t.route_id, st.stop_id,
           st.departure_time::interval AS dep
    FROM stop_times st
    JOIN trips t    ON t.trip_id = st.trip_id
    JOIN calendar c ON c.service_id = t.service_id
    WHERE c.wednesday AND st.departure_time IS NOT NULL
), gaps AS (
    SELECT route_id, stop_id,
           EXTRACT(HOUR FROM dep)::int % 24 AS hour_of_day,
           EXTRACT(EPOCH FROM (dep - LAG(dep)
               OVER (PARTITION BY route_id, stop_id ORDER BY dep)))/60 AS headway_min
    FROM weekday_dep
)
SELECT route_id, stop_id, hour_of_day,
       COUNT(*)                                                        AS departures,
       ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY headway_min)::numeric, 2) AS median_headway_min,
       ROUND(AVG(headway_min)::numeric, 2)                             AS mean_headway_min,
       (PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY headway_min) <= 10) AS is_high_frequency
FROM gaps
WHERE headway_min > 0
GROUP BY 1, 2, 3;

CREATE UNIQUE INDEX IF NOT EXISTS uq_headways
    ON mv_route_stop_headways (route_id, stop_id, hour_of_day);
CREATE INDEX IF NOT EXISTS idx_headways_highfreq
    ON mv_route_stop_headways (is_high_frequency) WHERE is_high_frequency;
