-- Additive transfer counts, one block of rows per service day.
--
-- Survival is a ratio of counts, so only the days not yet stored are computed.
-- Each period is stored at hour_of_day 0-23 plus a NULL row with the all-day
-- totals; the NULL row carries service_days, which cannot be recovered by
-- summing hours.
--
-- Every eligible day that no stored period covers is processed, so a missed
-- night is caught up on the next run. A pair newly admitted by
-- transfer_pairs.sql gets no rows for days already stored.

\set window_days 30

-- Maximum number of missing days per run. Override: psql -v max_days=30
\if :{?max_days}
\else
  \set max_days 3
\endif

\i metrics/transfer_counts_table.sql

-- Days still to compute, excluding today. Driven from the calendar and probed
-- against uq_stop_events_dedup (city, start_date) to avoid scanning
-- stop_events.
DROP TABLE IF EXISTS _todo;
CREATE UNLOGGED TABLE _todo AS
SELECT DISTINCT to_char(g.day, 'YYYYMMDD') AS start_date
FROM generate_series(current_date - :window_days, current_date - 1,
                     interval '1 day') AS g(day)
CROSS JOIN cities ct
WHERE EXISTS (
        SELECT 1 FROM stop_events se
        WHERE se.city = ct.city
          AND se.start_date = to_char(g.day, 'YYYYMMDD'))
  AND NOT EXISTS (
        SELECT 1 FROM transfer_counts tc
        WHERE g.day::date BETWEEN tc.period_start AND tc.period_end)
ORDER BY 1 DESC
LIMIT :max_days;
ANALYZE _todo;

-- Every city-day to be built, with its timezone.
DROP TABLE IF EXISTS _days;
CREATE UNLOGGED TABLE _days AS
SELECT ct.city, ct.timezone, d.start_date
FROM _todo d CROSS JOIN cities ct;
ANALYZE _days;

\echo 'days to compute:'
SELECT count(*) AS days, min(start_date) AS from_day, max(start_date) AS to_day
FROM _todo;

-- Driver sets, unique on (city, route, stop), so joining to them cannot
-- duplicate events.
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

-- The days' events with scheduled times attached; both sides are cut from
-- this one pass. Kept as its own table so the scan leads with (city,
-- start_date) and not with idx_stop_events_route_stop, which has no date.
DROP TABLE IF EXISTS _ev;
CREATE UNLOGGED TABLE _ev AS
WITH day_events AS MATERIALIZED (
    SELECT se.city, se.route_id, se.stop_id, se.start_date, se.trip_id,
           se.stop_sequence, se.arrival_time, se.departure_time, d.timezone
    FROM _days d
    JOIN stop_events se ON se.city = d.city AND se.start_date = d.start_date
    WHERE se.schedule_relationship = 0
      AND se.arrival_time IS NOT NULL
      AND se.arrival_time <= se.recorded_at
      -- VBB signals cancellation at trip level only.
      AND coalesce(se.trip_schedule_relationship, 0) <> ALL (ARRAY[3, 6])
)
SELECT e.city, e.route_id, e.stop_id, e.start_date,
       e.arrival_time, e.departure_time,
       ((e.start_date::date + st.arrival_time::interval)
           AT TIME ZONE e.timezone) AS sched_arr,
       ((e.start_date::date + st.departure_time::interval)
           AT TIME ZONE e.timezone) AS sched_dep
FROM day_events e
JOIN stop_times st ON st.city = e.city AND st.trip_id = e.trip_id
                  AND st.stop_id = e.stop_id
                  AND st.stop_sequence = e.stop_sequence;
CREATE INDEX ON _ev (city, route_id, stop_id);
ANALYZE _ev;

-- Receiving side. sched_dep may be null: such a stop can still be the vehicle
-- actually caught.
DROP TABLE IF EXISTS _rec;
CREATE UNLOGGED TABLE _rec AS
SELECT e.city, e.route_id, e.stop_id, e.start_date,
       e.sched_dep, e.departure_time AS actual_dep
FROM _ev e
JOIN _rec_stops rs ON rs.city = e.city AND rs.route_id = e.route_id
                  AND rs.stop_id = e.stop_id
WHERE e.departure_time IS NOT NULL;
CREATE INDEX ON _rec (city, route_id, stop_id, start_date, sched_dep);
CREATE INDEX ON _rec (city, route_id, stop_id, start_date, actual_dep);
ANALYZE _rec;

-- Generating side: scheduled and actual arrivals.
DROP TABLE IF EXISTS _gen;
CREATE UNLOGGED TABLE _gen AS
SELECT e.city, e.route_id, e.stop_id, e.start_date,
       e.sched_arr AS scheduled_arrival, e.arrival_time
FROM _ev e
JOIN _gen_stops gs ON gs.city = e.city AND gs.route_id = e.route_id
                  AND gs.stop_id = e.stop_id
WHERE e.sched_arr IS NOT NULL;
CREATE INDEX ON _gen (city, route_id, stop_id);
ANALYZE _gen;

-- Liu and Miller: the transfer is missed when the intended vehicle has
-- departed before the passenger reaches the stop.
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
       -- service_days: 1 per row here, summed by the rollup.
       1,
       count(*) FILTER (WHERE intended_dep IS NOT NULL),
       count(*) FILTER (WHERE intended_dep IS NOT NULL
                          AND caught_dep IS NOT NULL
                          AND caught_dep <= intended_dep),
       count(*) FILTER (WHERE caught_dep > intended_dep),
       -- Sums, not averages, so periods can be added.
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
DROP TABLE IF EXISTS _ev;
DROP TABLE IF EXISTS _rec;
DROP TABLE IF EXISTS _gen;
DROP TABLE IF EXISTS _rec_stops;
DROP TABLE IF EXISTS _gen_stops;
DROP TABLE IF EXISTS _todo;
DROP TABLE IF EXISTS _days;
