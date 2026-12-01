-- Buffer Time Index: 95th-percentile travel time over median travel time for
-- the same span. 1.0 means every run takes the same time.
--
-- 1. The unit of observation is one origin-destination leg: (route, first
--    stop, last stop, number of segments).
-- 2. A trip is split at observation gaps into runs of consecutive stops, and
--    each run is its own span.
-- 3. A span taking more than three times its scheduled time is a stale feed
--    record. It is flagged (anomaly_implausible), not dropped.
-- 4. VBB rounds delays to 60 s, so a Berlin leg has far fewer distinct travel
--    times than an Amsterdam one. distinct_travel_times is carried on every
--    row.
--
-- Travel time is arrival at the last stop minus departure from the first, and
-- needs prev_departure_time from migration 010.


-- Re-runnable: dropped in reverse dependency order.
DROP MATERIALIZED VIEW IF EXISTS mv_od_buffer_time;
DROP VIEW IF EXISTS v_route_buffer_time;
DROP VIEW IF EXISTS v_od_buffer_time;
DROP VIEW IF EXISTS v_trip_spans;


-- One row per unbroken run of consecutive observed stops within one trip,
-- with its scheduled counterpart.
CREATE OR REPLACE VIEW v_trip_spans AS
WITH seg AS (
    SELECT city, route_id, trip_id, start_date, stop_sequence,
           prev_stop_id, stop_id, prev_departure_time, arrival_time
    FROM v_trip_segments
    WHERE is_adjacent                      -- segment joins stop n-1 to stop n
      AND running_time IS NOT NULL
      AND NOT anomaly_running_negative     -- arrived before it left the last stop
      AND NOT anomaly_dwell_negative       -- departed before it arrived
), runs AS (
    -- stop_sequence - row_number() is constant within an unbroken run.
    SELECT *,
           stop_sequence - row_number() OVER (
               PARTITION BY city, trip_id, start_date ORDER BY stop_sequence
           ) AS run_key
    FROM seg
), spans AS (
    SELECT
        city, route_id, trip_id, start_date,
        count(*)                                                        AS segments,
        min(stop_sequence) - 1                                          AS from_seq,
        max(stop_sequence)                                              AS to_seq,
        (array_agg(prev_stop_id        ORDER BY stop_sequence))[1]      AS from_stop_id,
        (array_agg(stop_id             ORDER BY stop_sequence DESC))[1] AS to_stop_id,
        (array_agg(prev_departure_time ORDER BY stop_sequence))[1]      AS departed_at,
        (array_agg(arrival_time        ORDER BY stop_sequence DESC))[1] AS arrived_at
    FROM runs
    GROUP BY city, route_id, trip_id, start_date, run_key
    -- Shorter spans leave too few distinct values under 60 s rounding.
    HAVING count(*) >= 5
)
SELECT
    s.city, s.route_id, s.trip_id, s.start_date,
    s.segments, s.from_seq, s.to_seq,
    s.from_stop_id, s.to_stop_id,
    s.departed_at, s.arrived_at,
    extract(epoch FROM (s.arrived_at - s.departed_at))::int             AS travel_s,
    -- GTFS times run past 24:00:00, so cast to interval, not time.
    extract(epoch FROM (nullif(btrim(b.arrival_time), '')::interval
                      - nullif(btrim(a.departure_time), '')::interval))::int
                                                                        AS sched_travel_s,
    extract(epoch FROM (s.arrived_at - s.departed_at))::int
      - extract(epoch FROM (nullif(btrim(b.arrival_time), '')::interval
                          - nullif(btrim(a.departure_time), '')::interval))::int
                                                                        AS excess_s,
    -- Stale record: more than three times the scheduled time.
    (extract(epoch FROM (s.arrived_at - s.departed_at))
       > 3 * extract(epoch FROM (nullif(btrim(b.arrival_time), '')::interval
                               - nullif(btrim(a.departure_time), '')::interval))
    )                                                                   AS anomaly_implausible
FROM spans s
-- Four-column join to match idx_stop_times_lookup in full.
JOIN stop_times a ON a.city = s.city AND a.trip_id = s.trip_id
                 AND a.stop_id = s.from_stop_id AND a.stop_sequence = s.from_seq
JOIN stop_times b ON b.city = s.city AND b.trip_id = s.trip_id
                 AND b.stop_id = s.to_stop_id   AND b.stop_sequence = s.to_seq;


-- BTI per leg. No rows are filtered; is_reportable marks those that can
-- carry a P95.
CREATE OR REPLACE VIEW v_od_buffer_time AS
WITH agg AS (
    SELECT
        s.city, s.route_id, s.from_stop_id, s.to_stop_id, s.segments,
        count(*)                        AS trips,
        count(DISTINCT s.start_date)    AS service_days,
        count(DISTINCT s.travel_s)      AS distinct_travel_times,
        percentile_cont(0.5)  WITHIN GROUP (ORDER BY s.travel_s) AS median_s,
        percentile_cont(0.95) WITHIN GROUP (ORDER BY s.travel_s) AS p95_s,
        min(s.travel_s)                 AS min_travel_s,
        max(s.travel_s)                 AS max_travel_s,
        round(avg(s.sched_travel_s))::int AS sched_travel_s
    FROM v_trip_spans s
    WHERE NOT s.anomaly_implausible
      AND s.sched_travel_s > 0
    GROUP BY 1, 2, 3, 4, 5
)
SELECT
    a.city, a.route_id, r.route_short_name, r.route_type::int AS route_type,
    a.from_stop_id, fs.stop_name AS from_stop_name,
    a.to_stop_id,   ts.stop_name AS to_stop_name,
    a.segments, a.trips, a.service_days, a.distinct_travel_times,
    a.median_s::int                                 AS median_travel_s,
    a.p95_s::int                                    AS p95_travel_s,
    a.min_travel_s, a.max_travel_s, a.sched_travel_s,
    round((a.p95_s / nullif(a.median_s, 0))::numeric, 3)                     AS bti,
    round(((a.p95_s - a.median_s) / nullif(a.median_s, 0) * 100)::numeric, 1) AS buffer_pct,
    -- Typical run against the timetable.
    round((a.median_s / nullif(a.sched_travel_s, 0))::numeric, 3)            AS median_vs_sched,
    -- Floors: 30 trips and 10 distinct travel times.
    (a.trips >= 30 AND a.distinct_travel_times >= 10)                       AS is_reportable
FROM agg a
JOIN routes r  ON r.city = a.city AND r.route_id = a.route_id
LEFT JOIN stops fs ON fs.city = a.city AND fs.stop_id = a.from_stop_id
LEFT JOIN stops ts ON ts.city = a.city AND ts.stop_id = a.to_stop_id;


-- Route rollup: median of the route's reportable legs.
CREATE OR REPLACE VIEW v_route_buffer_time AS
SELECT
    city, route_id, route_short_name, route_type,
    count(*)                                                            AS legs,
    sum(trips)                                                          AS trips,
    max(service_days)                                                   AS service_days,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY bti)::numeric, 3) AS bti,
    min(bti)                                                            AS bti_best_leg,
    max(bti)                                                            AS bti_worst_leg,
    round(avg(distinct_travel_times)::numeric, 1)                       AS avg_distinct_travel_times
FROM v_od_buffer_time
WHERE is_reportable
GROUP BY 1, 2, 3, 4;


-- The same leg-level metric, materialised. Identical in definition to
-- v_od_buffer_time so the two can be timed against each other.
DROP MATERIALIZED VIEW IF EXISTS mv_od_buffer_time;
CREATE MATERIALIZED VIEW mv_od_buffer_time AS
SELECT * FROM v_od_buffer_time;

CREATE UNIQUE INDEX uq_od_buffer_time
    ON mv_od_buffer_time (city, route_id, from_stop_id, to_stop_id, segments);
CREATE INDEX idx_od_buffer_time_reportable
    ON mv_od_buffer_time (city, bti) WHERE is_reportable;
