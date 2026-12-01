-- Migration 007: rebuild every derived object against the city dimension.
--
-- 1. The timezone comes from cities.timezone.
-- 2. Service calendars are read in both GTFS dialects: Berlin ships
--    calendar.txt with weekday flags, the Dutch feed ships only
--    calendar_dates.txt with explicit dates.

-- The lookup index must include city or the enrichment join degrades to a scan.
DROP INDEX IF EXISTS idx_stop_times_lookup;
CREATE INDEX idx_stop_times_lookup
    ON stop_times (city, trip_id, stop_id, stop_sequence);

-- Weekdays each service operates on, for both dialects.
-- dow: 0 = Sunday .. 6 = Saturday.
CREATE OR REPLACE VIEW v_service_weekdays AS
-- dialect A: calendar.txt weekday flags
SELECT city, service_id, d AS dow
FROM calendar,
     LATERAL (VALUES (0, sunday), (1, monday), (2, tuesday), (3, wednesday),
                     (4, thursday), (5, friday), (6, saturday)) AS v(d, runs)
WHERE runs
UNION
-- dialect B: calendar_dates.txt, exception_type 1 = service added
SELECT DISTINCT city, service_id,
       EXTRACT(DOW FROM to_date(date, 'YYYYMMDD'))::int
FROM calendar_dates
WHERE exception_type = 1;

-- Clean read surface
CREATE OR REPLACE VIEW v_stop_events_clean AS
SELECT
    se.id, se.city, se.trip_id, se.route_id, se.stop_id, se.stop_sequence,
    se.start_date, se.arrival_time, se.departure_time, se.recorded_at,

    ((se.start_date::date + st.arrival_time::interval)
        AT TIME ZONE ct.timezone)                    AS scheduled_arrival,

    COALESCE(
        se.arrival_delay,
        EXTRACT(EPOCH FROM (se.arrival_time
            - ((se.start_date::date + st.arrival_time::interval)
                AT TIME ZONE ct.timezone)))::int
    )                                                AS delay_seconds,

    CASE
        WHEN se.arrival_delay IS NOT NULL           THEN 'feed'
        WHEN st.trip_id IS NOT NULL
         AND se.arrival_time IS NOT NULL            THEN 'derived'
        ELSE 'unknown'
    END                                              AS delay_source,

    (st.trip_id IS NOT NULL)                         AS joined_to_static,
    (se.arrival_time IS NOT NULL
     AND se.arrival_time <= se.recorded_at)          AS is_observed

FROM stop_events se
JOIN cities ct ON ct.city = se.city
LEFT JOIN stop_times st
       ON st.city          = se.city
      AND st.trip_id       = se.trip_id
      AND st.stop_id       = se.stop_id
      AND st.stop_sequence = se.stop_sequence
WHERE se.schedule_relationship = 0;

CREATE OR REPLACE VIEW v_observations AS
SELECT * FROM v_stop_events_clean
WHERE is_observed AND delay_source <> 'unknown';

-- Derived columns (Wu), partitioned by city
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
    arrival_time, departure_time, recorded_at, scheduled_arrival,
    delay_seconds, delay_source,
    departure_time - arrival_time AS dwell_time,
    CASE WHEN prev_stop_sequence = stop_sequence - 1
         THEN arrival_time - prev_departure_time END AS running_time,
    (prev_stop_sequence = stop_sequence - 1)         AS is_adjacent,
    (departure_time < arrival_time)                  AS anomaly_dwell_negative,
    (prev_stop_sequence = stop_sequence - 1
     AND arrival_time < prev_departure_time)         AS anomaly_running_negative
FROM ordered;

-- Static objects, per city
DROP MATERIALIZED VIEW IF EXISTS mv_route_stop_headways;
CREATE MATERIALIZED VIEW mv_route_stop_headways AS
WITH weekday_dep AS (
    SELECT st.city, t.route_id, st.stop_id, st.departure_time::interval AS dep
    FROM stop_times st
    JOIN trips t              ON t.city = st.city AND t.trip_id = st.trip_id
    JOIN v_service_weekdays w ON w.city = t.city  AND w.service_id = t.service_id
    WHERE w.dow = 3                       -- Wednesday, a representative weekday
      AND st.departure_time IS NOT NULL
), gaps AS (
    SELECT city, route_id, stop_id,
           EXTRACT(HOUR FROM dep)::int % 24 AS hour_of_day,
           EXTRACT(EPOCH FROM (dep - LAG(dep)
               OVER (PARTITION BY city, route_id, stop_id ORDER BY dep)))/60
               AS headway_min
    FROM weekday_dep
)
SELECT city, route_id, stop_id, hour_of_day,
       COUNT(*) AS departures,
       ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY headway_min)::numeric, 2)
           AS median_headway_min,
       ROUND(AVG(headway_min)::numeric, 2) AS mean_headway_min,
       (PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY headway_min) <= 10)
           AS is_high_frequency
FROM gaps
WHERE headway_min > 0
GROUP BY 1, 2, 3, 4;

CREATE UNIQUE INDEX uq_headways
    ON mv_route_stop_headways (city, route_id, stop_id, hour_of_day);
CREATE INDEX idx_headways_highfreq
    ON mv_route_stop_headways (city, is_high_frequency) WHERE is_high_frequency;

DROP MATERIALIZED VIEW IF EXISTS mv_transfer_candidates;
DROP MATERIALIZED VIEW IF EXISTS mv_route_stops;

CREATE MATERIALIZED VIEW mv_route_stops AS
SELECT DISTINCT st.city, t.route_id, st.stop_id
FROM stop_times st
JOIN trips t ON t.city = st.city AND t.trip_id = st.trip_id;

CREATE UNIQUE INDEX uq_route_stops ON mv_route_stops (city, route_id, stop_id);
CREATE INDEX idx_route_stops_stop ON mv_route_stops (city, stop_id);

CREATE MATERIALIZED VIEW mv_transfer_candidates AS
SELECT DISTINCT ON (city, generating_route_id, receiving_route_id, generating_stop_id)
       city, generating_route_id, generating_stop_id,
       receiving_route_id, receiving_stop_id, walk_m,
       ROUND(walk_m / 1.2)::int AS walk_seconds
FROM (
    SELECT a.city, ga.route_id AS generating_route_id, a.stop_id AS generating_stop_id,
           gb.route_id AS receiving_route_id, b.stop_id AS receiving_stop_id,
           ROUND(ST_Distance(a.geom::geography, b.geom::geography)::numeric, 1) AS walk_m
    FROM stops a
    -- Transfers stay within one city.
    JOIN stops b
      ON b.city = a.city
     AND ST_DWithin(a.geom::geography, b.geom::geography, 100)
    JOIN mv_route_stops ga ON ga.city = a.city AND ga.stop_id = a.stop_id
    JOIN mv_route_stops gb ON gb.city = b.city AND gb.stop_id = b.stop_id
    WHERE ga.route_id <> gb.route_id
      AND a.geom IS NOT NULL AND b.geom IS NOT NULL
) c
ORDER BY city, generating_route_id, receiving_route_id, generating_stop_id, walk_m;

CREATE UNIQUE INDEX uq_transfer_candidates
    ON mv_transfer_candidates (city, generating_route_id, receiving_route_id, generating_stop_id);
CREATE INDEX idx_transfer_generating
    ON mv_transfer_candidates (city, generating_stop_id, generating_route_id);
CREATE INDEX idx_transfer_receiving
    ON mv_transfer_candidates (city, receiving_stop_id, receiving_route_id);
