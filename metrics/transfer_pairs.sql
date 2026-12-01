-- Which transfers are worth measuring. Rebuilt weekly: the set changes with
-- the timetable, not with a day of observations.
--
-- Sightings are counted from stop_events directly. The >= 20 threshold is
-- measured against the current window, so the set grows over time, and a
-- newly admitted pair has no rows in transfer_counts for days already stored.
-- Such a pair shows a small service_days and a wide Wilson interval.

\set window_days 30

-- Timetable-derived objects; they depend on static GTFS only.

DROP MATERIALIZED VIEW IF EXISTS mv_route_patterns CASCADE;
CREATE MATERIALIZED VIEW mv_route_patterns AS
WITH trip_len AS (
    SELECT st.city, t.route_id, coalesce(t.direction_id, 0) AS direction_id,
           st.trip_id, count(*) AS n_stops,
           row_number() OVER (PARTITION BY st.city, t.route_id,
                                           coalesce(t.direction_id, 0)
                              ORDER BY count(*) DESC, st.trip_id) AS rn
    FROM stop_times st
    JOIN trips t ON t.city = st.city AND t.trip_id = st.trip_id
    GROUP BY 1, 2, 3, 4
)
SELECT tl.city, tl.route_id, tl.direction_id,
       st.stop_id, st.stop_sequence,
       -- Scheduled times, so a journey can be costed in minutes. Interval, not
       -- time, because GTFS times run past 24:00.
       st.arrival_time::interval   AS sched_arr,
       st.departure_time::interval AS sched_dep
FROM trip_len tl
JOIN stop_times st ON st.city = tl.city AND st.trip_id = tl.trip_id
WHERE tl.rn = 1;

CREATE UNIQUE INDEX uq_route_patterns
    ON mv_route_patterns (city, route_id, direction_id, stop_sequence);
CREATE INDEX idx_route_patterns_stop ON mv_route_patterns (city, stop_id);
CREATE INDEX idx_route_patterns_route ON mv_route_patterns (city, route_id, stop_id);


-- Hours of the day each line runs, from the timetable (hour modulo 24), so
-- the journey search does not offer lines outside their service span.
DROP MATERIALIZED VIEW IF EXISTS mv_route_hours CASCADE;
CREATE MATERIALIZED VIEW mv_route_hours AS
SELECT st.city, t.route_id,
       (floor(extract(epoch FROM coalesce(st.departure_time, st.arrival_time)::interval)
              / 3600)::int % 24) AS hour_of_day,
       count(*) AS departures
FROM stop_times st
JOIN trips t ON t.city = st.city AND t.trip_id = st.trip_id
WHERE coalesce(st.departure_time, st.arrival_time) IS NOT NULL
GROUP BY 1, 2, 3;

CREATE UNIQUE INDEX uq_route_hours ON mv_route_hours (city, route_id, hour_of_day);


CREATE TABLE IF NOT EXISTS transfer_pairs (
    city                text NOT NULL,
    generating_route_id text NOT NULL,
    generating_stop_id  text NOT NULL,
    receiving_route_id  text NOT NULL,
    receiving_stop_id   text NOT NULL,
    walk_m              double precision,
    walk_seconds        integer,
    rebuilt_at          timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (city, generating_route_id, generating_stop_id,
                 receiving_route_id, receiving_stop_id)
);

DROP TABLE IF EXISTS _lc;
CREATE UNLOGGED TABLE _lc AS
SELECT city, route_id, stop_id, count(*) AS n
FROM stop_events
WHERE schedule_relationship = 0
  AND arrival_time IS NOT NULL
  AND arrival_time <= recorded_at
  AND recorded_at > now() - make_interval(days => :window_days)
  AND coalesce(trip_schedule_relationship, 0) <> ALL (ARRAY[3, 6])
GROUP BY 1, 2, 3;
CREATE UNIQUE INDEX ON _lc (city, route_id, stop_id);
ANALYZE _lc;

BEGIN;
TRUNCATE transfer_pairs;
INSERT INTO transfer_pairs (city, generating_route_id, generating_stop_id,
                            receiving_route_id, receiving_stop_id,
                            walk_m, walk_seconds)
SELECT DISTINCT ON (tc.city, rg.route_short_name, rr.route_short_name, s.stop_name)
       tc.city, tc.generating_route_id, tc.generating_stop_id,
       tc.receiving_route_id, tc.receiving_stop_id, tc.walk_m, tc.walk_seconds
FROM mv_transfer_candidates tc
JOIN _lc gl ON gl.city = tc.city AND gl.route_id = tc.generating_route_id
           AND gl.stop_id = tc.generating_stop_id AND gl.n >= 20
JOIN _lc rl ON rl.city = tc.city AND rl.route_id = tc.receiving_route_id
           AND rl.stop_id = tc.receiving_stop_id AND rl.n >= 20
JOIN stops  s  ON s.city  = tc.city AND s.stop_id  = tc.generating_stop_id
JOIN routes rg ON rg.city = tc.city AND rg.route_id = tc.generating_route_id
JOIN routes rr ON rr.city = tc.city AND rr.route_id = tc.receiving_route_id
-- One entry per line pair per station.
ORDER BY tc.city, rg.route_short_name, rr.route_short_name, s.stop_name, tc.walk_m;
COMMIT;

CREATE INDEX IF NOT EXISTS idx_transfer_pairs_gen
    ON transfer_pairs (city, generating_route_id, generating_stop_id);
CREATE INDEX IF NOT EXISTS idx_transfer_pairs_rec
    ON transfer_pairs (city, receiving_route_id, receiving_stop_id);
ANALYZE transfer_pairs;

DROP TABLE IF EXISTS _lc;
