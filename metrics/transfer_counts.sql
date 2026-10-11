-- Additive transfer counts, one block of rows per service day.
--
-- Survival is a ratio of counts, and counts add. Recomputing 30 days every
-- night took 4h13m on the VM; computing only the days not yet stored takes a
-- thirtieth of that and does not grow as the database does.
--
-- Rows are stored at two granularities per period: hour_of_day 0-23, and a
-- NULL row holding that period's all-day totals. The NULL row is not
-- redundant -- it carries service_days, which cannot be recovered by summing
-- hours, since one day contributes to many of them.
--
-- Self-healing by design: it processes every eligible day that no stored
-- period covers. Normally that is yesterday. After an outage it is the days
-- that were missed, and after a seed it is everything since the baseline.

\set window_days 30

-- How many missing days one run may process. A backlog is caught up over
-- several nights rather than in one long job, which is the whole point of
-- doing this incrementally. Override with: psql -v max_days=30
\if :{?max_days}
\else
  \set max_days 3
\endif

\i metrics/transfer_counts_table.sql

-- Which days still need computing. Today is excluded: it is still being
-- collected, and a day recorded once is never revisited.
DROP TABLE IF EXISTS _todo;
CREATE UNLOGGED TABLE _todo AS
SELECT DISTINCT se.start_date
FROM stop_events se
WHERE se.start_date::date BETWEEN current_date - :window_days AND current_date - 1
  AND NOT EXISTS (
        SELECT 1 FROM transfer_counts tc
        WHERE se.start_date::date BETWEEN tc.period_start AND tc.period_end)
-- Most recent first: the useful end of the window fills in first.
ORDER BY se.start_date DESC
LIMIT :max_days;
ANALYZE _todo;

\echo 'days to compute:'
SELECT count(*) AS days, min(start_date) AS from_day, max(start_date) AS to_day
FROM _todo;

-- Driver sets. Joining stop_events directly to transfer_pairs would multiply
-- each event by the number of pairs it takes part in, and collapsing that with
-- GROUP BY would also merge two genuine vehicles that share a stop, a day and
-- a timestamp. These are unique on (city, route, stop), so the join cannot
-- duplicate, and they are small enough to drive index probes.
DROP TABLE IF EXISTS _rec_stops;
CREATE UNLOGGED TABLE _rec_stops AS
SELECT DISTINCT city, receiving_route_id AS route_id, receiving_stop_id AS stop_id
FROM transfer_pairs;
CREATE UNIQUE INDEX ON _rec_stops (city, route_id, stop_id);
ANALYZE _rec_stops;

DROP TABLE IF EXISTS _gen_stops;
CREATE UNLOGGED TABLE _gen_stops AS
SELECT DISTINCT city, generating_route_id AS route_id, generating_stop_id AS stop_id
FROM transfer_pairs;
CREATE UNIQUE INDEX ON _gen_stops (city, route_id, stop_id);
ANALYZE _gen_stops;

-- Receiving side: scheduled and actual departures, for the days in question.
DROP TABLE IF EXISTS _rec;
CREATE UNLOGGED TABLE _rec AS
SELECT se.city, se.route_id, se.stop_id, se.start_date,
       ((se.start_date::date + st.departure_time::interval)
           AT TIME ZONE ct.timezone) AS sched_dep,
       se.departure_time             AS actual_dep
FROM _rec_stops rs
JOIN stop_events se ON se.city = rs.city AND se.route_id = rs.route_id
                   AND se.stop_id = rs.stop_id
JOIN _todo d ON d.start_date = se.start_date
JOIN cities ct ON ct.city = se.city
JOIN stop_times st ON st.city = se.city AND st.trip_id = se.trip_id
                  AND st.stop_id = se.stop_id
                  AND st.stop_sequence = se.stop_sequence
WHERE se.schedule_relationship = 0
  AND se.departure_time IS NOT NULL
  AND se.arrival_time IS NOT NULL
  AND se.arrival_time <= se.recorded_at
  -- VBB signals cancellation at TRIP level only: the stop rows stay
  -- SCHEDULED while the trip carries CANCELED. Without this the vehicle counts
  -- as having run. v_observations filters it; inlining the view's predicates
  -- by hand is what lost it.
  AND coalesce(se.trip_schedule_relationship, 0) <> ALL (ARRAY[3, 6]);
CREATE INDEX ON _rec (city, route_id, stop_id, start_date, sched_dep);
CREATE INDEX ON _rec (city, route_id, stop_id, start_date, actual_dep);
ANALYZE _rec;

-- Generating side: scheduled and actual arrivals.
DROP TABLE IF EXISTS _gen;
CREATE UNLOGGED TABLE _gen AS
SELECT se.city, se.route_id, se.stop_id, se.start_date,
       ((se.start_date::date + st.arrival_time::interval)
           AT TIME ZONE ct.timezone) AS scheduled_arrival,
       se.arrival_time
FROM _gen_stops gs
JOIN stop_events se ON se.city = gs.city AND se.route_id = gs.route_id
                   AND se.stop_id = gs.stop_id
JOIN _todo d ON d.start_date = se.start_date
JOIN cities ct ON ct.city = se.city
JOIN stop_times st ON st.city = se.city AND st.trip_id = se.trip_id
                  AND st.stop_id = se.stop_id
                  AND st.stop_sequence = se.stop_sequence
WHERE se.schedule_relationship = 0
  AND se.arrival_time IS NOT NULL
  AND se.arrival_time <= se.recorded_at
  AND st.arrival_time IS NOT NULL
  -- VBB signals cancellation at TRIP level only: the stop rows stay
  -- SCHEDULED while the trip carries CANCELED. Without this the vehicle counts
  -- as having run. v_observations filters it; inlining the view's predicates
  -- by hand is what lost it.
  AND coalesce(se.trip_schedule_relationship, 0) <> ALL (ARRAY[3, 6]);
CREATE INDEX ON _gen (city, route_id, stop_id);
ANALYZE _gen;

-- Liu et al.: the transfer is missed when the vehicle the timetable intended
-- you to catch has already departed by the time you reach the stop.
INSERT INTO transfer_counts
    (city, generating_route_id, generating_stop_id,
     receiving_route_id, receiving_stop_id, walk_m, walk_seconds,
     period_start, period_end, hour_of_day, service_days,
     evaluated, made, missed, penalty_sum_s, slack_sum_s)
WITH evaluated AS (
    SELECT p.city, p.generating_route_id, p.generating_stop_id,
           p.receiving_route_id, p.receiving_stop_id, p.walk_m, p.walk_seconds,
           g.start_date,
           extract(hour FROM (g.arrival_time AT TIME ZONE ct.timezone))::int AS hour_of_day,
           g.scheduled_arrival,
           i.actual_dep AS intended_dep, i.sched_dep AS intended_sched,
           c.actual_dep AS caught_dep
    FROM transfer_pairs p
    JOIN cities ct ON ct.city = p.city
    JOIN _gen g ON g.city = p.city AND g.route_id = p.generating_route_id
               AND g.stop_id = p.generating_stop_id
    LEFT JOIN LATERAL (
        SELECT r.actual_dep, r.sched_dep FROM _rec r
        WHERE r.city = p.city AND r.route_id = p.receiving_route_id
          AND r.stop_id = p.receiving_stop_id AND r.start_date = g.start_date
          AND r.sched_dep >= g.scheduled_arrival + make_interval(secs => p.walk_seconds)
        ORDER BY r.sched_dep LIMIT 1
    ) i ON TRUE
    LEFT JOIN LATERAL (
        SELECT r.actual_dep FROM _rec r
        WHERE r.city = p.city AND r.route_id = p.receiving_route_id
          AND r.stop_id = p.receiving_stop_id AND r.start_date = g.start_date
          AND r.actual_dep >= g.arrival_time + make_interval(secs => p.walk_seconds)
        ORDER BY r.actual_dep LIMIT 1
    ) c ON TRUE
)
SELECT city, generating_route_id, generating_stop_id,
       receiving_route_id, receiving_stop_id, max(walk_m), max(walk_seconds),
       start_date::date, start_date::date, hour_of_day,
       -- Always 1 here, since every row covers a single day. It becomes a
       -- count of days when periods are summed: days of service on the
       -- all-day rows, days that hour ran on the hourly ones.
       1,
       count(*) FILTER (WHERE intended_dep IS NOT NULL),
       count(*) FILTER (WHERE intended_dep IS NOT NULL
                          AND caught_dep IS NOT NULL
                          AND caught_dep <= intended_dep),
       count(*) FILTER (WHERE caught_dep > intended_dep),
       -- Sums, not averages: an average cannot be added to tomorrow's.
       sum(extract(epoch FROM (caught_dep - intended_dep)))
           FILTER (WHERE caught_dep > intended_dep),
       sum(extract(epoch FROM (intended_sched
               - (scheduled_arrival + make_interval(secs => walk_seconds)))))
           FILTER (WHERE intended_dep IS NOT NULL)
FROM evaluated
GROUP BY GROUPING SETS (
    (city, generating_route_id, generating_stop_id,
     receiving_route_id, receiving_stop_id, start_date),
    (city, generating_route_id, generating_stop_id,
     receiving_route_id, receiving_stop_id, start_date, hour_of_day)
)
HAVING count(*) FILTER (WHERE intended_dep IS NOT NULL) >= 1;

-- Age out whole periods past the window.
DELETE FROM transfer_counts WHERE period_end < current_date - :window_days;

ANALYZE transfer_counts;
DROP TABLE IF EXISTS _rec;
DROP TABLE IF EXISTS _gen;
DROP TABLE IF EXISTS _rec_stops;
DROP TABLE IF EXISTS _gen_stops;
DROP TABLE IF EXISTS _todo;
