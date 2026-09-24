-- Migration 004 — derived columns (Wu et al. rule-based inference)
--
-- The buffer time index is defined over travel time, and nothing in
-- stop_events holds one: it stores instants per stop, never the interval
-- between stops. Wu's inference step supplies the two missing quantities:
--
--   running time  R_ta = A_ta - D_(t-1)a   (arrival here - departure from previous stop)
--   dwell time    W_ta = D_ta - A_ta       (departure here - arrival here)
--
-- Wu also imposes monotonicity: arrival and departure must strictly advance
-- along a trip. They null out violations because they feed an LSTM. We flag
-- instead — the anomaly rate is itself a result the scorecard has to report,
-- and nulling destroys the evidence.

-- Dropped rather than replaced: CREATE OR REPLACE cannot add or reorder
-- columns in an existing view. Nothing depends on this view yet.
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
    -- rows without a sequence cannot be ordered within the trip, so they can
    -- never form a segment (about 2% of the feed)
    WHERE o.stop_sequence IS NOT NULL
    WINDOW w AS (PARTITION BY o.trip_id, o.start_date ORDER BY o.stop_sequence)
)
SELECT
    trip_id, route_id, city, start_date,
    stop_id, stop_sequence, prev_stop_id, prev_stop_sequence,
    arrival_time, departure_time, recorded_at, scheduled_arrival,
    delay_seconds, delay_source,

    departure_time - arrival_time AS dwell_time,

    -- Only a gap of exactly one is a real segment. stop_sequence is contiguous
    -- in this feed (every step is +1), so the previous *observed* stop being
    -- seq-1 proves nothing was skipped. When the scraper missed the
    -- intervening stop, LAG would otherwise silently span several segments and
    -- report the total as one.
    CASE WHEN prev_stop_sequence = stop_sequence - 1
         THEN arrival_time - prev_departure_time END AS running_time,

    (prev_stop_sequence = stop_sequence - 1) AS is_adjacent,

    -- Wu's monotonicity violations. Both are physically impossible.
    (departure_time < arrival_time)                                   AS anomaly_dwell_negative,
    (prev_stop_sequence = stop_sequence - 1
     AND arrival_time < prev_departure_time)                          AS anomaly_running_negative
FROM ordered;


-- ---------------------------------------------------------------------------
-- Scheduled headways, from static GTFS only. Needed to decide where excess
-- wait time is even defined: it is a high-frequency measure, conventionally
-- headway <= 10 min, because below that passengers stop consulting timetables.
--
-- Restricted to weekday services. stop_times carries a time but no date, so
-- mixing weekday and weekend patterns would interleave departures that never
-- actually run on the same day and understate every headway.
-- ---------------------------------------------------------------------------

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
