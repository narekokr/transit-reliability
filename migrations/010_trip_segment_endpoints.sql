-- Migration 010 — expose the segment's starting instant on v_trip_segments
--
-- The buffer time index is defined over travel time, and a passenger's travel
-- time from A to B is `arrival at B - departure from A`. That interval includes
-- the dwells at every stop in between, which are part of the journey and a real
-- source of its variability.
--
-- v_trip_segments already computes LAG(departure_time) in order to derive
-- running_time, but it does not select it, so a consumer summing running_time
-- over a span silently omits every intermediate dwell. Reconstructing it from
-- sum(running_time) + sum(dwell_time) - last dwell works but is fragile: one
-- NULL departure_time nulls the whole sum.
--
-- Exposing the column is the honest fix. Nothing else about the view changes;
-- the definition below is 007's with one line added.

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
