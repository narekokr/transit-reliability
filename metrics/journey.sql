-- Journey search: A to B with up to two transfers, annotated with measured
-- survival. Two objects, both refreshed by cron rather than computed per
-- request, because a single transfer's survival takes seconds against a few
-- million observations and a journey needs several of them at once.

-- Measurement window. The API reports `window_days` alongside every
-- figure, so the precompute has to cover the same span or the response
-- describes one thing and the number means another. It also bounds the
-- build: without it this reads every observation ever collected and gets
-- permanently slower as the database grows.
\set window_days 30

-- ---------------------------------------------------------------------------
-- 1. Route patterns: the ordered stop list a route actually serves.
--
-- A route has many trips with slightly different stop lists (short workings,
-- night variants). For deciding "can I ride route R from X to Y", the longest
-- trip in each direction is a good enough representative and keeps the graph
-- small: one row per route, direction and stop instead of one per trip.
-- ---------------------------------------------------------------------------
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
       -- Scheduled times carried along so a journey can be costed in minutes
       -- rather than in stops. Without them the search ranks a detour via the
       -- airport alongside a direct ride, because 84 stops and 4 stops are
       -- both just "a number of hops". GTFS times are text and run past 24h
       -- for after-midnight service, hence interval rather than time.
       st.arrival_time::interval   AS sched_arr,
       st.departure_time::interval AS sched_dep
FROM trip_len tl
JOIN stop_times st ON st.city = tl.city AND st.trip_id = tl.trip_id
WHERE tl.rn = 1;

CREATE UNIQUE INDEX uq_route_patterns
    ON mv_route_patterns (city, route_id, direction_id, stop_sequence);
CREATE INDEX idx_route_patterns_stop ON mv_route_patterns (city, stop_id);
CREATE INDEX idx_route_patterns_route ON mv_route_patterns (city, route_id, stop_id);


-- ---------------------------------------------------------------------------
-- 2. Measured survival per transfer candidate.
--
-- Liu et al.: a transfer is missed when the vehicle the timetable intended you
-- to catch has already departed by the time you could be at the receiving
-- stop. Precomputed for every pair worth measuring, so a journey can multiply
-- several together instantly instead of spending ~26s per transfer.
--
-- Two filters do the heavy lifting, and without them this does not finish.
-- There are 251k geometric candidates; joined to observations that is 10.5M
-- rows each needing two lookups. Keeping only pairs where both legs have at
-- least 20 sightings, and one entry per line pair per station rather than per
-- platform combination, leaves 22.9k pairs: an 11x cut with no loss of
-- meaning, since a pair seen three times yields a percentage that says nothing
-- and a passenger picks the shortest walk anyway.
-- ---------------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mv_transfer_survival;  -- from earlier attempts

DROP TABLE IF EXISTS _leg_counts;
CREATE UNLOGGED TABLE _leg_counts AS
SELECT city, route_id, stop_id, count(*) AS n
FROM v_observations
WHERE recorded_at > now() - make_interval(days => :window_days)
GROUP BY 1, 2, 3;
CREATE UNIQUE INDEX ON _leg_counts (city, route_id, stop_id);
ANALYZE _leg_counts;

DROP TABLE IF EXISTS _pairs;
CREATE UNLOGGED TABLE _pairs AS
SELECT DISTINCT ON (tc.city, rg.route_short_name, rr.route_short_name, s.stop_name)
       tc.city, tc.generating_route_id, tc.generating_stop_id,
       tc.receiving_route_id, tc.receiving_stop_id, tc.walk_m, tc.walk_seconds
FROM mv_transfer_candidates tc
JOIN _leg_counts gl ON gl.city = tc.city AND gl.route_id = tc.generating_route_id
                   AND gl.stop_id = tc.generating_stop_id AND gl.n >= 20
JOIN _leg_counts rl ON rl.city = tc.city AND rl.route_id = tc.receiving_route_id
                   AND rl.stop_id = tc.receiving_stop_id AND rl.n >= 20
JOIN stops  s  ON s.city  = tc.city AND s.stop_id  = tc.generating_stop_id
JOIN routes rg ON rg.city = tc.city AND rg.route_id = tc.generating_route_id
JOIN routes rr ON rr.city = tc.city AND rr.route_id = tc.receiving_route_id
ORDER BY tc.city, rg.route_short_name, rr.route_short_name, s.stop_name, tc.walk_m;
CREATE INDEX ON _pairs (city, generating_route_id, generating_stop_id);
-- Both sides. The receiving columns drive the lookup that builds _rec_legs,
-- and with only the generating index that probe had nothing to use.
CREATE INDEX ON _pairs (city, receiving_route_id, receiving_stop_id);
ANALYZE _pairs;

-- Staged into indexed tables: written as CTEs the next-departure lookup is a
-- scan of the whole receiving set per arrival, because an intermediate result
-- cannot carry an index.
--
-- Driven from the distinct stops involved, not from the observation set. Read
-- straight off v_observations this took 3.5 hours and never finished: the view
-- joins 11M stop_events to 11M stop_times, these queries then joined
-- stop_times a SECOND time on the identical key to read the scheduled
-- departure, and with work_mem at 16MB both hashes spilled to disk and the
-- backend sat in DataFileRead. Starting from the ~20k (route, stop) pairs that
-- are actually involved turns an 11M x 11M hash into index probes, and the
-- single stop_times join supplies the scheduled time that the second join was
-- being added to fetch.
DROP TABLE IF EXISTS _rec_stops;
CREATE UNLOGGED TABLE _rec_stops AS
SELECT DISTINCT city, receiving_route_id AS route_id, receiving_stop_id AS stop_id
FROM _pairs;
CREATE UNIQUE INDEX ON _rec_stops (city, route_id, stop_id);
ANALYZE _rec_stops;

DROP TABLE IF EXISTS _gen_stops;
CREATE UNLOGGED TABLE _gen_stops AS
SELECT DISTINCT city, generating_route_id AS route_id, generating_stop_id AS stop_id
FROM _pairs;
CREATE UNIQUE INDEX ON _gen_stops (city, route_id, stop_id);
ANALYZE _gen_stops;

-- The predicates below are v_observations inlined: schedule_relationship = 0
-- from the view, is_observed as arrival_time <= recorded_at, and delay_source
-- <> 'unknown', which the stop_times match already guarantees once
-- arrival_time is present.
--
-- st.departure_time is deliberately NOT required to be non-null. A row with no
-- scheduled departure can never be chosen as the intended departure, but it can
-- still be the vehicle actually caught, so dropping it would change the result.
DROP TABLE IF EXISTS _rec_legs;
CREATE UNLOGGED TABLE _rec_legs AS
SELECT se.city, se.route_id, se.stop_id, se.start_date,
       ((se.start_date::date + st.departure_time::interval)
           AT TIME ZONE ct.timezone) AS sched_dep,
       se.departure_time             AS actual_dep
FROM _rec_stops rs
JOIN stop_events se ON se.city = rs.city AND se.route_id = rs.route_id
                   AND se.stop_id = rs.stop_id
JOIN cities ct ON ct.city = se.city
JOIN stop_times st ON st.city = se.city AND st.trip_id = se.trip_id
                  AND st.stop_id = se.stop_id
                  AND st.stop_sequence = se.stop_sequence
WHERE se.schedule_relationship = 0
  AND se.departure_time IS NOT NULL
  AND se.arrival_time IS NOT NULL
  AND se.arrival_time <= se.recorded_at
  AND se.recorded_at > now() - make_interval(days => :window_days);
CREATE INDEX ON _rec_legs (city, route_id, stop_id, start_date, sched_dep);
CREATE INDEX ON _rec_legs (city, route_id, stop_id, start_date, actual_dep);
ANALYZE _rec_legs;

DROP TABLE IF EXISTS _gen_legs;
CREATE UNLOGGED TABLE _gen_legs AS
SELECT se.city, se.route_id, se.stop_id, se.start_date,
       ((se.start_date::date + st.arrival_time::interval)
           AT TIME ZONE ct.timezone) AS scheduled_arrival,
       se.arrival_time
FROM _gen_stops gs
JOIN stop_events se ON se.city = gs.city AND se.route_id = gs.route_id
                   AND se.stop_id = gs.stop_id
JOIN cities ct ON ct.city = se.city
JOIN stop_times st ON st.city = se.city AND st.trip_id = se.trip_id
                  AND st.stop_id = se.stop_id
                  AND st.stop_sequence = se.stop_sequence
WHERE se.schedule_relationship = 0
  AND se.arrival_time IS NOT NULL
  AND se.arrival_time <= se.recorded_at
  AND st.arrival_time IS NOT NULL
  AND se.recorded_at > now() - make_interval(days => :window_days);
CREATE INDEX ON _gen_legs (city, route_id, stop_id);
ANALYZE _gen_legs;

-- A plain table, not a materialized view. A matview records a permanent
-- dependency on everything it selects from, so the staging tables could never
-- be dropped afterwards and the script halted on its own cleanup every run.
-- A table built by CREATE TABLE AS carries no such dependency.
DROP TABLE IF EXISTS transfer_survival;
CREATE TABLE transfer_survival AS
WITH evaluated AS (
    SELECT p.city, p.generating_route_id, p.generating_stop_id,
           p.receiving_route_id, p.receiving_stop_id, p.walk_m, p.walk_seconds,
           g.start_date,
           extract(hour FROM (g.arrival_time AT TIME ZONE ct.timezone))::int AS hour_of_day,
           g.scheduled_arrival,
           i.actual_dep AS intended_dep, i.sched_dep AS intended_sched,
           c.actual_dep AS caught_dep
    FROM _pairs p
    JOIN cities ct ON ct.city = p.city
    JOIN _gen_legs g ON g.city = p.city AND g.route_id = p.generating_route_id
                    AND g.stop_id = p.generating_stop_id
    LEFT JOIN LATERAL (
        SELECT r.actual_dep, r.sched_dep FROM _rec_legs r
        WHERE r.city = p.city AND r.route_id = p.receiving_route_id
          AND r.stop_id = p.receiving_stop_id AND r.start_date = g.start_date
          AND r.sched_dep >= g.scheduled_arrival + make_interval(secs => p.walk_seconds)
        ORDER BY r.sched_dep LIMIT 1
    ) i ON TRUE
    LEFT JOIN LATERAL (
        SELECT r.actual_dep FROM _rec_legs r
        WHERE r.city = p.city AND r.route_id = p.receiving_route_id
          AND r.stop_id = p.receiving_stop_id AND r.start_date = g.start_date
          AND r.actual_dep >= g.arrival_time + make_interval(secs => p.walk_seconds)
        ORDER BY r.actual_dep LIMIT 1
    ) c ON TRUE
)
SELECT city, generating_route_id, generating_stop_id,
       receiving_route_id, receiving_stop_id, walk_m, walk_seconds,
       -- NULL means the all-day total; 0-23 is that hour. One view holds both
       -- so the API never has to compute the hourly breakdown live, which was
       -- the expensive half of the request.
       hour_of_day,
       count(*) FILTER (WHERE intended_dep IS NOT NULL)                 AS evaluated,
       count(*) FILTER (WHERE intended_dep IS NOT NULL
                          AND caught_dep IS NOT NULL
                          AND caught_dep <= intended_dep)               AS made,
       round(100.0 * count(*) FILTER (WHERE intended_dep IS NOT NULL
                          AND caught_dep IS NOT NULL
                          AND caught_dep <= intended_dep)
             / nullif(count(*) FILTER (WHERE intended_dep IS NOT NULL), 0), 1)
                                                                        AS survival_pct,
       round(avg(extract(epoch FROM (caught_dep - intended_dep)))
             FILTER (WHERE caught_dep > intended_dep))                  AS avg_penalty_s,
       -- How long the timetable means you to stand there: from the moment the
       -- walk is done to the intended vehicle's scheduled departure. This is
       -- the only defensible wait figure for a transfer. Headway/2 assumes you
       -- arrive at a random moment, which is exactly what a scheduled
       -- connection is not, and without any wait at all a journey with two
       -- changes costs less than the direct ride it replaces.
       round(avg(extract(epoch FROM (intended_sched
                 - (scheduled_arrival + make_interval(secs => walk_seconds)))))
             FILTER (WHERE intended_dep IS NOT NULL))                   AS avg_slack_s,
       count(DISTINCT start_date)                                       AS service_days
FROM evaluated
GROUP BY GROUPING SETS (
    (city, generating_route_id, generating_stop_id,
     receiving_route_id, receiving_stop_id, walk_m, walk_seconds),
    (city, generating_route_id, generating_stop_id,
     receiving_route_id, receiving_stop_id, walk_m, walk_seconds, hour_of_day)
)
-- Totals need 20 observed transfers to be worth reporting; an hour bucket is
-- necessarily thinner, so it only has to be non-empty. The UI shows the count
-- alongside, so a thin hour is visible as thin rather than hidden.
HAVING count(*) FILTER (WHERE intended_dep IS NOT NULL) >= 1;

CREATE UNIQUE INDEX uq_transfer_survival
    ON transfer_survival (city, generating_route_id, generating_stop_id,
                          receiving_route_id, receiving_stop_id, hour_of_day)
    NULLS NOT DISTINCT;
CREATE INDEX idx_transfer_survival_from
    ON transfer_survival (city, generating_stop_id);
CREATE INDEX idx_transfer_survival_to
    ON transfer_survival (city, receiving_stop_id);
ANALYZE transfer_survival;

DROP TABLE IF EXISTS _rec_legs;
DROP TABLE IF EXISTS _gen_legs;
DROP TABLE IF EXISTS _leg_counts;
DROP TABLE IF EXISTS _rec_stops;
DROP TABLE IF EXISTS _gen_stops;
DROP TABLE IF EXISTS _pairs;
