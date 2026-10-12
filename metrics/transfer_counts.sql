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
--
-- It heals gaps in the day axis, not in the pair axis: a pair that only just
-- cleared the threshold in transfer_pairs gets no rows for the days already
-- stored. See the note in metrics/transfer_pairs.sql for why that is left
-- alone and how it shows up in the output.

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
--
-- Driven from the calendar, not from stop_events. Asking stop_events which
-- days it holds means reading all of it -- nothing indexes start_date on its
-- own -- to produce twenty dates. Probing "does this city have this day"
-- instead is one lookup per city-day against uq_stop_events_dedup, whose
-- leading columns are (city, start_date).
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
-- Most recent first: the useful end of the window fills in first.
ORDER BY 1 DESC
LIMIT :max_days;
ANALYZE _todo;

-- Every city-day to be built, carrying the timezone the local clock needs.
-- This is what the scans below lead with.
DROP TABLE IF EXISTS _days;
CREATE UNLOGGED TABLE _days AS
SELECT ct.city, ct.timezone, d.start_date
FROM _todo d CROSS JOIN cities ct;
ANALYZE _days;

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

-- The three days' events, scheduled times attached. Both sides below are cut
-- from this one pass.
--
-- It has to be its own table. With _rec_stops present in the same query the
-- planner drives from it through idx_stop_events_route_stop (city, route_id,
-- stop_id) -- 14k cheap-looking probes -- but that index carries no date, so
-- each probe walks a stop's entire history and the day filter discards the
-- rest afterwards: 3.0m buffers read and 15.3m of 16m rows thrown away, to
-- build three days. That is how the incremental job came to take longer than
-- the full rebuild it replaced. With only _days to join against, the day has
-- to lead, and (city, start_date) is what uq_stop_events_dedup indexes.
--
-- Joining stop_times here rather than once per side also halves the random
-- probes into it, and it is the larger table of the two.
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
FROM day_events e
JOIN stop_times st ON st.city = e.city AND st.trip_id = e.trip_id
                  AND st.stop_id = e.stop_id
                  AND st.stop_sequence = e.stop_sequence;
CREATE INDEX ON _ev (city, route_id, stop_id);
ANALYZE _ev;

-- Receiving side: scheduled and actual departures. sched_dep is allowed to be
-- null -- a stop with no scheduled departure can never be the intended one,
-- but it can still be the vehicle actually caught.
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
DROP TABLE IF EXISTS _ev;
DROP TABLE IF EXISTS _rec;
DROP TABLE IF EXISTS _gen;
DROP TABLE IF EXISTS _rec_stops;
DROP TABLE IF EXISTS _gen_stops;
DROP TABLE IF EXISTS _todo;
DROP TABLE IF EXISTS _days;
