-- Full rebuild of transfer_survival over the whole window. Reference
-- implementation, not the scheduled job: it took 4h13m on the VM. The nightly
-- path is
--     metrics/transfer_pairs.sql    (weekly, timetable-derived)
--     metrics/transfer_counts.sql   (the days not yet stored)
--     metrics/transfer_rollup.sql   (aggregate into transfer_survival)

-- Measurement window; must match the window_days the API reports.
--     psql -v window_days=7 -f metrics/journey.sql
\if :{?window_days}
\else
  \set window_days 30
\endif

\i metrics/wilson.sql

-- Survival per transfer candidate (Liu and Miller): a transfer is missed when
-- the intended vehicle has departed before the passenger can reach the
-- receiving stop. Only pairs where both legs have at least 20 sightings are
-- kept, one per line pair per station.
DROP MATERIALIZED VIEW IF EXISTS mv_transfer_survival;  -- from earlier attempts

-- Sightings per line and stop, counted off stop_events directly with
-- v_observations' predicates inlined. Same population as transfer_pairs.sql.
DROP TABLE IF EXISTS _leg_counts;
CREATE UNLOGGED TABLE _leg_counts AS
SELECT city, route_id, stop_id, count(*) AS n
FROM stop_events
WHERE schedule_relationship = 0
  AND arrival_time IS NOT NULL
  AND arrival_time <= recorded_at
  AND recorded_at > now() - make_interval(days => :window_days)
  AND coalesce(trip_schedule_relationship, 0) <> ALL (ARRAY[3, 6])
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
CREATE INDEX ON _pairs (city, receiving_route_id, receiving_stop_id);
ANALYZE _pairs;

-- Staged into indexed tables so the next-departure lookup can use an index.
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

-- One sequential pass over the window with the schedule attached once; both
-- leg tables are cut from it. Kept as its own statement so the planner does
-- not drive from _rec_stops through idx_stop_events_route_stop, which has no
-- time column. Predicates are v_observations', inlined.
DROP TABLE IF EXISTS _ev;
CREATE UNLOGGED TABLE _ev AS
WITH window_events AS MATERIALIZED (
    SELECT se.city, se.route_id, se.stop_id, se.start_date, se.trip_id,
           se.stop_sequence, se.arrival_time, se.departure_time, ct.timezone
    FROM stop_events se
    JOIN cities ct ON ct.city = se.city
    WHERE se.schedule_relationship = 0
      AND se.arrival_time IS NOT NULL
      AND se.arrival_time <= se.recorded_at
      AND se.recorded_at > now() - make_interval(days => :window_days)
      -- VBB signals cancellation at trip level only.
      AND coalesce(se.trip_schedule_relationship, 0) <> ALL (ARRAY[3, 6])
)
SELECT e.city, e.route_id, e.stop_id, e.start_date,
       e.arrival_time, e.departure_time,
       ((e.start_date::date + st.arrival_time::interval)
           AT TIME ZONE e.timezone) AS sched_arr,
       ((e.start_date::date + st.departure_time::interval)
           AT TIME ZONE e.timezone) AS sched_dep
FROM window_events e
JOIN stop_times st ON st.city = e.city AND st.trip_id = e.trip_id
                  AND st.stop_id = e.stop_id
                  AND st.stop_sequence = e.stop_sequence;
CREATE INDEX ON _ev (city, route_id, stop_id);
ANALYZE _ev;

-- Receiving side. sched_dep may be null: such a stop can still be the vehicle
-- actually caught.
DROP TABLE IF EXISTS _rec_legs;
CREATE UNLOGGED TABLE _rec_legs AS
SELECT e.city, e.route_id, e.stop_id, e.start_date, e.sched_dep,
       e.departure_time AS actual_dep
FROM _ev e
JOIN _rec_stops rs ON rs.city = e.city AND rs.route_id = e.route_id
                  AND rs.stop_id = e.stop_id
WHERE e.departure_time IS NOT NULL;
CREATE INDEX ON _rec_legs (city, route_id, stop_id, start_date, sched_dep);
CREATE INDEX ON _rec_legs (city, route_id, stop_id, start_date, actual_dep);
ANALYZE _rec_legs;

-- Generating side: scheduled and actual arrivals.
DROP TABLE IF EXISTS _gen_legs;
CREATE UNLOGGED TABLE _gen_legs AS
SELECT e.city, e.route_id, e.stop_id, e.start_date,
       e.sched_arr AS scheduled_arrival, e.arrival_time
FROM _ev e
JOIN _gen_stops gs ON gs.city = e.city AND gs.route_id = e.route_id
                  AND gs.stop_id = e.stop_id
WHERE e.sched_arr IS NOT NULL;
CREATE INDEX ON _gen_legs (city, route_id, stop_id);
ANALYZE _gen_legs;

-- A plain table, so the staging tables can be dropped afterwards.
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
       -- NULL is the all-day total; 0-23 is that hour.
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
       -- Lower Wilson bound; the API ranks on it.
       round((100.0 * wilson_lower(
                 (count(*) FILTER (WHERE intended_dep IS NOT NULL
                                     AND caught_dep IS NOT NULL
                                     AND caught_dep <= intended_dep))::bigint,
                 (count(*) FILTER (WHERE intended_dep IS NOT NULL))::bigint))::numeric, 1)
                                                                        AS survival_lo_pct,
       round(avg(extract(epoch FROM (caught_dep - intended_dep)))
             FILTER (WHERE caught_dep > intended_dep))                  AS avg_penalty_s,
       -- Scheduled wait: end of walk to the intended vehicle's departure.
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
-- Totals need 20 observed transfers; an hour bucket only has to be non-empty.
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

DROP TABLE IF EXISTS _ev;
DROP TABLE IF EXISTS _rec_legs;
DROP TABLE IF EXISTS _gen_legs;
DROP TABLE IF EXISTS _leg_counts;
DROP TABLE IF EXISTS _rec_stops;
DROP TABLE IF EXISTS _gen_stops;
DROP TABLE IF EXISTS _pairs;
