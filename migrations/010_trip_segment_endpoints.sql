-- Migration 010: expose prev_departure_time on v_trip_segments.
--
-- Travel time from A to B is arrival at B minus departure from A, dwells
-- included. The view is 007's with one column added.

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
    WHERE o.stop_sequence IS NOT NULL
    WINDOW w AS (PARTITION BY o.city, o.trip_id, o.start_date
                 ORDER BY o.stop_sequence)
)
SELECT
    trip_id, route_id, city, start_date,
    stop_id, stop_sequence, prev_stop_id, prev_stop_sequence,
    arrival_time, departure_time, prev_departure_time,
    recorded_at, scheduled_arrival,
    delay_seconds, delay_source,
    departure_time - arrival_time AS dwell_time,
    CASE WHEN prev_stop_sequence = stop_sequence - 1
         THEN arrival_time - prev_departure_time END AS running_time,
    (prev_stop_sequence = stop_sequence - 1)         AS is_adjacent,
    (departure_time < arrival_time)                  AS anomaly_dwell_negative,
    (prev_stop_sequence = stop_sequence - 1
     AND arrival_time < prev_departure_time)         AS anomaly_running_negative
FROM ordered;
