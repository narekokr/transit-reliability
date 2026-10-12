-- REFERENCE IMPLEMENTATION -- not the scheduled job.
--
-- This recomputes transfer survival over the whole window from scratch. It is
-- kept because it is the baseline the incremental path is measured against,
-- and because it is the only version that can rebuild the table from nothing.
--
-- Do not put it in cron. On the VM it ran for 4h13m, against 1m54s for the
-- same 21 days through metrics/transfer_counts.sql plus 3.6s to roll up.
--
-- That 4h13m predates the single-pass fix below, so it was partly measuring a
-- bad plan rather than the cost of a full rebuild, and it is due re-timing. A
-- baseline running a worse plan than the thing it is compared against flatters
-- the comparison. The structural claim survives whatever the new number is:
-- this reads every observation in the window every time, so its cost grows
-- with the window, while the incremental path reads one day and does not.
--
-- The nightly chain is:
--     metrics/transfer_pairs.sql    (weekly, timetable-derived)
--     metrics/transfer_counts.sql   (the days not yet stored)
--     metrics/transfer_rollup.sql   (aggregate into transfer_survival)

-- Measurement window. The API reports `window_days` alongside every
-- figure, so the precompute has to cover the same span or the response
-- describes one thing and the number means another. It also bounds the
-- build: without it this reads every observation ever collected and gets
-- permanently slower as the database grows.
-- Overridable, because "its cost grows with the window" is a claim this
-- script is the only thing able to measure:
--     psql -v window_days=7 -f metrics/journey.sql
\if :{?window_days}
\else
  \set window_days 30
\endif

\i metrics/wilson.sql

-- ---------------------------------------------------------------------------
-- 1. Route patterns: the ordered stop list a route actually serves.
--
-- A route has many trips with slightly different stop lists (short workings,
-- night variants). For deciding "can I ride route R from X to Y", the longest
-- trip in each direction is a good enough representative and keeps the graph
-- small: one row per route, direction and stop instead of one per trip.
-- ---------------------------------------------------------------------------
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

-- How often each line was seen at each stop, which is all the threshold below
-- needs. Counted off stop_events rather than through v_observations: the view
-- joins every event to its schedule row, and counting sightings does not need
-- the schedule at all. The predicates here are the view's, inlined.
--
-- This is the population metrics/transfer_pairs.sql counts, so the pair set
-- derived here is the pair set the nightly job uses. A baseline that measures
-- a different set of pairs is not a baseline.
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
-- Both sides. The receiving columns drive the lookup that builds _rec_legs,
-- and with only the generating index that probe had nothing to use.
CREATE INDEX ON _pairs (city, receiving_route_id, receiving_stop_id);
ANALYZE _pairs;

-- Staged into indexed tables: written as CTEs the next-departure lookup is a
-- scan of the whole receiving set per arrival, because an intermediate result
-- cannot carry an index.
--
-- These two hold the distinct (route, stop) pairs each side of a transfer
-- involves -- about 20k of them. They are what the leg tables are cut down to,
-- but NOT what the scan is driven from; see _ev below for why that distinction
-- is the difference between minutes and hours.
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

-- One pass over the window with the schedule attached once. Both leg tables
-- are cut from this.
--
-- It has to be its own statement. With _rec_stops present in the same query
-- the planner drives from it through idx_stop_events_route_stop (city,
-- route_id, stop_id): ~28k index probes, each of which looks cheap and each of
-- which walks that stop's whole stored history, because that index carries no
-- time column and the window predicate can only be applied to the rows it
-- returns. Then _gen_legs does the same work over again. Reordering the joins
-- does not change the plan; removing the thing it wants to drive from does.
-- With nothing but the window predicate available, the scan is sequential, and
-- stop_times -- the larger of the two tables -- is probed once per event
-- instead of twice.
--
-- Same mistake and same fix as _ev in metrics/transfer_counts.sql, where it
-- cost 3.0m random buffer reads to build three days.
--
-- The predicates are v_observations inlined: schedule_relationship = 0 from
-- the view, is_observed as arrival_time <= recorded_at, and delay_source
-- <> 'unknown', which the stop_times match already guarantees once
-- arrival_time is present.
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
      -- VBB signals cancellation at TRIP level only: the stop rows stay
      -- SCHEDULED while the trip carries CANCELED. Without this the vehicle
      -- counts as having run. v_observations filters it; inlining the view's
      -- predicates by hand is what lost it.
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

-- Receiving side: scheduled and actual departures. sched_dep is deliberately
-- NOT required to be non-null -- a stop with no scheduled departure can never
-- be chosen as the intended vehicle, but it can still be the one actually
-- caught, so dropping it would change the result.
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
       -- The bound the API ranks on. Here as well as in transfer_rollup.sql
       -- because the API selects this column, and a rebuild from nothing that
       -- omits it leaves the journey search querying a table that cannot
       -- answer it.
       round((100.0 * wilson_lower(
                 (count(*) FILTER (WHERE intended_dep IS NOT NULL
                                     AND caught_dep IS NOT NULL
                                     AND caught_dep <= intended_dep))::bigint,
                 (count(*) FILTER (WHERE intended_dep IS NOT NULL))::bigint))::numeric, 1)
                                                                        AS survival_lo_pct,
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

DROP TABLE IF EXISTS _ev;
DROP TABLE IF EXISTS _rec_legs;
DROP TABLE IF EXISTS _gen_legs;
DROP TABLE IF EXISTS _leg_counts;
DROP TABLE IF EXISTS _rec_stops;
DROP TABLE IF EXISTS _gen_stops;
DROP TABLE IF EXISTS _pairs;
