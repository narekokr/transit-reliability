-- Additive punctuality counts per stop per service day.
--
-- The map needs punctuality per *stop*; route_punctuality has it per route,
-- and a route's figure cannot be pushed down to the stops it serves.
--
-- Everything stored here is a count or a sum, so it adds. That is not an
-- accident of what the map happens to need: it is the reason the map can show
-- a *median* of nothing. The one aggregate that would have been natural here
-- -- median delay per stop -- is the one that cannot be stored this way, and
-- it is also the one Berlin's minute-rounded feed makes useless: half of its
-- observed rows are exactly zero, so a median map would be a flat field. The
-- share of arrivals more than five minutes late survives that rounding and
-- varies from 0 to 62 percent across stations.
--
-- So this is the third place in the project where the metric's algebra and
-- the storage design turned out to be the same question, and the first where
-- the data quality finding chose the metric.
--
-- Keyed on stop_id, never on stop_name. Grouping platforms into a station is
-- done at read time, where it is a presentation choice and cannot orphan
-- stored history -- see the transfer_counts defect for what the other way
-- round costs.
--
--     psql -v ON_ERROR_STOP=1 -f metrics/stop_counts.sql            -- nightly
--     psql -v ON_ERROR_STOP=1 -v max_days=30 -f metrics/stop_counts.sql  -- seed

\set window_days 30

-- How many missing days one run may process. Same reasoning as
-- transfer_counts: a backlog is caught up over several nights rather than in
-- one long job.
\if :{?max_days}
\else
  \set max_days 3
\endif

CREATE TABLE IF NOT EXISTS stop_day_counts (
    city          text   NOT NULL,
    stop_id       text   NOT NULL,
    service_day   date   NOT NULL,
    observations  bigint NOT NULL,
    -- Sums, not averages. An average cannot be added to tomorrow's.
    sum_delay_s   numeric,
    n_late_5min   bigint NOT NULL,
    n_late_1min   bigint NOT NULL,
    n_early_1min  bigint NOT NULL,
    computed_at   timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (city, stop_id, service_day)
);

CREATE INDEX IF NOT EXISTS idx_stop_day_counts_day
    ON stop_day_counts (service_day);

-- Which days still need computing. Today is excluded: it is still being
-- collected. Probing "does this city have this day" is one lookup per
-- city-day against uq_stop_events_dedup, whose leading columns are
-- (city, start_date); asking stop_events which days it holds would read all
-- of it.
DROP TABLE IF EXISTS _sd_todo;
CREATE UNLOGGED TABLE _sd_todo AS
SELECT DISTINCT to_char(g.day, 'YYYYMMDD') AS start_date
FROM generate_series(current_date - :window_days, current_date - 1,
                     interval '1 day') AS g(day)
CROSS JOIN cities ct
WHERE EXISTS (
        SELECT 1 FROM stop_events se
        WHERE se.city = ct.city
          AND se.start_date = to_char(g.day, 'YYYYMMDD'))
  AND NOT EXISTS (
        SELECT 1 FROM stop_day_counts c
        WHERE c.service_day = g.day::date)
ORDER BY 1 DESC
LIMIT :max_days;
ANALYZE _sd_todo;

DROP TABLE IF EXISTS _sd_days;
CREATE UNLOGGED TABLE _sd_days AS
SELECT ct.city, ct.timezone, d.start_date
FROM _sd_todo d CROSS JOIN cities ct;
ANALYZE _sd_days;

\echo 'days to compute:'
SELECT count(*) AS days, min(start_date) AS from_day, max(start_date) AS to_day
FROM _sd_todo;

-- One pass per day, led by (city, start_date) so the day filter reaches the
-- index rather than being applied after a stop's whole history is walked.
--
-- The schedule join is LEFT: a row whose feed states a delay needs no
-- schedule at all, and requiring one would silently drop the 1.6 percent of
-- Berlin rows that never match static GTFS. Rows with neither a stated delay
-- nor a schedule to difference against carry no measurement and are excluded
-- by the HAVING below -- this is v_observations' delay_source <> 'unknown',
-- inlined so the window filter reaches the scan.
INSERT INTO stop_day_counts
    (city, stop_id, service_day, observations,
     sum_delay_s, n_late_5min, n_late_1min, n_early_1min)
SELECT e.city, e.stop_id, e.service_day,
       count(*),
       sum(e.delay_s),
       count(*) FILTER (WHERE e.delay_s >  300),
       count(*) FILTER (WHERE e.delay_s >   60),
       count(*) FILTER (WHERE e.delay_s <  -60)
FROM (
    SELECT se.city, se.stop_id, d.start_date::date AS service_day,
           coalesce(se.arrival_delay,
                    extract(epoch FROM se.arrival_time
                            - ((se.start_date::date + st.arrival_time::interval)
                               AT TIME ZONE d.timezone))::int) AS delay_s
    FROM _sd_days d
    JOIN stop_events se ON se.city = d.city AND se.start_date = d.start_date
    LEFT JOIN stop_times st ON st.city = se.city AND st.trip_id = se.trip_id
                           AND st.stop_id = se.stop_id
                           AND st.stop_sequence = se.stop_sequence
    WHERE se.schedule_relationship = 0
      AND coalesce(se.trip_schedule_relationship, 0) <> ALL (ARRAY[3, 6])
      -- is_observed: the vehicle had reached the stop when the row was
      -- published. A prediction about the future is not a measurement.
      AND se.arrival_time IS NOT NULL
      AND se.arrival_time <= se.recorded_at
) e
WHERE e.delay_s IS NOT NULL
GROUP BY 1, 2, 3;

-- Age out whole days past the window.
DELETE FROM stop_day_counts WHERE service_day < current_date - :window_days;

ANALYZE stop_day_counts;

DROP TABLE IF EXISTS _sd_todo;
DROP TABLE IF EXISTS _sd_days;

\echo 'stored:'
SELECT count(*) AS rows,
       count(DISTINCT stop_id) AS stops,
       count(DISTINCT service_day) AS days,
       min(service_day) AS from_day, max(service_day) AS to_day
FROM stop_day_counts;
