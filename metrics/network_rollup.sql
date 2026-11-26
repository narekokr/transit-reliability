-- Network-level punctuality, precomputed so a page can read it.
--
-- v_route_punctuality already answers these questions, but it is a plain view
-- over v_observations: every call re-joins six million stop events to the
-- schedule. That is fine for a report generated once and written to a file,
-- which is what dashboard.py does, and useless behind an endpoint someone is
-- clicking filters on. These tables are the same numbers, computed once.
--
-- Note what could not follow transfer_survival's incremental design. Survival
-- is a ratio of counts, and counts add, so a day can be computed once and
-- summed forever. A median does not add: the median of thirty days is not any
-- function of thirty daily medians. So this rebuilds the whole window in one
-- pass, and the window is what makes that affordable rather than any clever
-- structure. It is the clearest case in the project of the metric's algebra
-- deciding the schema.
--
--     psql -v ON_ERROR_STOP=1 -f metrics/network_rollup.sql

\set window_days 30

-- One pass over the window, with the schedule attached. Everything below is
-- an aggregate of this. v_stop_events_clean's predicates are inlined rather
-- than selected through the view so the window filter reaches the scan.
DROP TABLE IF EXISTS _obs;
CREATE UNLOGGED TABLE _obs AS
SELECT se.city, se.route_id, se.start_date,
       extract(hour FROM (se.arrival_time AT TIME ZONE ct.timezone))::int AS hour_of_day,
       st.trip_id IS NOT NULL AS joined_to_static,
       CASE WHEN se.arrival_delay IS NOT NULL THEN 'feed'
            WHEN st.trip_id IS NOT NULL THEN 'derived'
            ELSE 'unknown' END AS delay_source,
       coalesce(se.arrival_delay,
                extract(epoch FROM se.arrival_time
                        - ((se.start_date::date + st.arrival_time::interval)
                           AT TIME ZONE ct.timezone))::int) AS delay_seconds
FROM stop_events se
JOIN cities ct ON ct.city = se.city
LEFT JOIN stop_times st ON st.city = se.city AND st.trip_id = se.trip_id
                       AND st.stop_id = se.stop_id
                       AND st.stop_sequence = se.stop_sequence
WHERE se.schedule_relationship = 0
  AND coalesce(se.trip_schedule_relationship, 0) <> ALL (ARRAY[3, 6])
  -- is_observed: the vehicle had actually reached the stop when we saw the
  -- row. Predictions about the future are not measurements.
  AND se.arrival_time IS NOT NULL
  AND se.arrival_time <= se.recorded_at
  AND se.start_date::date > current_date - :window_days;
CREATE INDEX ON _obs (city, route_id);
ANALYZE _obs;


-- Headline figures, one row per city. This is the top of the page, and the
-- only place the two cities are directly comparable without a filter.
DROP TABLE IF EXISTS network_summary;
CREATE TABLE network_summary AS
WITH obs AS (
    SELECT city,
           count(*)                                              AS observations,
           count(*) FILTER (WHERE delay_source <> 'unknown')      AS measurable,
           count(DISTINCT route_id)                              AS routes,
           count(DISTINCT start_date)                            AS service_days,
           round(100.0 * count(*) FILTER (WHERE joined_to_static)
                 / nullif(count(*), 0), 1)                       AS pct_joined,
           round(100.0 * count(*) FILTER (WHERE delay_source = 'feed')
                 / nullif(count(*) FILTER (WHERE delay_source <> 'unknown'), 0), 1)
                                                                 AS pct_delay_from_feed
    FROM _obs GROUP BY 1
), delays AS (
    SELECT city,
           percentile_cont(0.5)  WITHIN GROUP (ORDER BY delay_seconds)::int AS median_delay_s,
           percentile_cont(0.95) WITHIN GROUP (ORDER BY delay_seconds)::int AS p95_delay_s,
           round(100.0 * count(*) FILTER (WHERE delay_seconds >  300)
                 / nullif(count(*), 0), 1)                       AS pct_late_5min,
           round(100.0 * count(*) FILTER (WHERE delay_seconds >   60)
                 / nullif(count(*), 0), 1)                       AS pct_late_1min,
           round(100.0 * count(*) FILTER (WHERE delay_seconds <  -60)
                 / nullif(count(*), 0), 1)                       AS pct_early_1min,
           -- How finely does this publisher actually state a delay?
           --
           -- The data quality finding of Sec. 4 turned into a column. It is
           -- measured, never configured: a third city classifies itself the
           -- day it is added, and if VBB starts emitting seconds this stops
           -- saying 60 without anyone editing anything.
           --
           -- These ride inside the percentile aggregate rather than in a CTE
           -- of their own. 'feed' is a subset of the <> 'unknown' this CTE
           -- already filters to, so FILTER reaches it, and the counts cost
           -- nothing beyond the scan being made anyway. Written as a separate
           -- CTE it was a second pass over 37M rows for four integers.
           --
           -- Two restrictions are load-bearing:
           --   delay_source = 'feed'  -- a derived delay is our own arithmetic
           --                             and is per-second by construction, so
           --                             counting it measures us, not VBB.
           --   delay_seconds <> 0     -- zero is a multiple of 60 and is also
           --                             the modal value, so it drags every
           --                             city toward 60 and destroys the clean
           --                             1/60 null.
           -- _obs already drops cancelled trips, which matters here because
           -- those rows echo the scheduled time back with delay exactly 0 and
           -- would pile onto that same point.
           count(*) FILTER (WHERE delay_source = 'feed' AND delay_seconds <> 0)
                                                             AS n_stated,
           count(*) FILTER (WHERE delay_source = 'feed' AND delay_seconds <> 0
                              AND delay_seconds % 60 = 0)    AS n_on_minute,
           count(*) FILTER (WHERE delay_source = 'feed')     AS n_stated_incl_zero,
           count(*) FILTER (WHERE delay_source = 'feed'
                              AND delay_seconds % 60 = 0)    AS n_on_minute_incl_zero
    FROM _obs WHERE delay_source <> 'unknown' GROUP BY 1
), polls AS (
    SELECT city, count(*) AS polls_24h,
           round(100.0 * count(*) FILTER (WHERE ok) / nullif(count(*), 0), 1) AS uptime_pct,
           max(started_at) AS last_poll
    FROM ingestion_runs
    WHERE started_at > now() - interval '24 hours'
    GROUP BY 1
)
SELECT c.city, c.full_name, :window_days AS window_days,
       o.observations, o.measurable, o.routes, o.service_days,
       o.pct_joined, o.pct_delay_from_feed,
       d.median_delay_s, d.p95_delay_s,
       d.pct_late_5min, d.pct_late_1min, d.pct_early_1min,
       d.n_stated,
       round(100.0 * d.n_on_minute / nullif(d.n_stated, 0), 1)
                                                        AS pct_delay_on_minute,
       round(100.0 * d.n_on_minute_incl_zero
             / nullif(d.n_stated_incl_zero, 0), 1)      AS pct_delay_on_minute_incl_zero,
       -- The implied resolution, in seconds. Chance alignment is 1/60; a
       -- publisher emitting whole minutes lands near 100%. The threshold is
       -- ten times chance, which no feed observed here comes anywhere near
       -- from either side -- Berlin sits around 80%, Amsterdam around 1%.
       -- NULL means not enough stated delays to judge, which is honest and
       -- is not the same as "per second".
       CASE WHEN coalesce(d.n_stated, 0) < 10000 THEN NULL
            WHEN d.n_on_minute::numeric / d.n_stated >= 10.0 / 60 THEN 60
            ELSE 1 END                                  AS delay_resolution_s,
       p.polls_24h, p.uptime_pct, p.last_poll,
       now() AS computed_at
FROM cities c
LEFT JOIN obs o    ON o.city = c.city
LEFT JOIN delays d ON d.city = c.city
LEFT JOIN polls p  ON p.city = c.city;
CREATE UNIQUE INDEX uq_network_summary ON network_summary (city);


-- Per line. The table the page filters and sorts.
DROP TABLE IF EXISTS route_punctuality;
CREATE TABLE route_punctuality AS
WITH base AS (
    SELECT o.city, o.route_id,
           count(*)                        AS observations,
           count(DISTINCT o.start_date)    AS service_days,
           round(avg(o.delay_seconds))::int AS mean_delay_s,
           percentile_cont(0.5)  WITHIN GROUP (ORDER BY o.delay_seconds)::int AS median_delay_s,
           percentile_cont(0.95) WITHIN GROUP (ORDER BY o.delay_seconds)::int AS p95_delay_s,
           round(100.0 * count(*) FILTER (WHERE o.delay_seconds > 300)
                 / count(*), 1)            AS pct_late_5min,
           round(100.0 * count(*) FILTER (WHERE o.delay_seconds > 60)
                 / count(*), 1)            AS pct_late_1min,
           round(100.0 * count(*) FILTER (WHERE o.delay_seconds < -60)
                 / count(*), 1)            AS pct_early_1min
    FROM _obs o
    WHERE o.delay_source <> 'unknown'
    GROUP BY 1, 2
), per_day AS (
    SELECT city, route_id, start_date,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY delay_seconds) AS med
    FROM _obs WHERE delay_source <> 'unknown' GROUP BY 1, 2, 3
), halves AS (
    -- Split each line's service days in two and compare the halves. A line
    -- whose lateness is a pattern lands in the same place on both; one driven
    -- by a single bad afternoon does not. Printing a headline delay without
    -- this is how a route with four observations becomes "the worst line".
    SELECT city, route_id,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY med)
               FILTER (WHERE half = 1)::int AS median_half1_s,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY med)
               FILTER (WHERE half = 2)::int AS median_half2_s
    FROM (SELECT *, ntile(2) OVER (PARTITION BY city, route_id ORDER BY start_date) AS half
          FROM per_day) t
    GROUP BY 1, 2
)
SELECT b.city, b.route_id, r.route_short_name, r.route_long_name,
       r.route_type::int AS route_type,
       b.observations, b.service_days,
       b.mean_delay_s, b.median_delay_s, b.p95_delay_s,
       b.pct_late_5min, b.pct_late_1min, b.pct_early_1min,
       h.median_half1_s, h.median_half2_s,
       abs(coalesce(h.median_half1_s, 0) - coalesce(h.median_half2_s, 0)) AS half_gap_s,
       now() AS computed_at
FROM base b
JOIN routes r ON r.city = b.city AND r.route_id = b.route_id
LEFT JOIN halves h ON h.city = b.city AND h.route_id = b.route_id;
CREATE UNIQUE INDEX uq_route_punctuality ON route_punctuality (city, route_id);
CREATE INDEX idx_route_punctuality_name ON route_punctuality (city, route_short_name);


-- Per line per hour, for the detail view behind one line.
DROP TABLE IF EXISTS route_punctuality_hourly;
CREATE TABLE route_punctuality_hourly AS
SELECT o.city, o.route_id, o.hour_of_day,
       count(*) AS observations,
       percentile_cont(0.5)  WITHIN GROUP (ORDER BY o.delay_seconds)::int AS median_delay_s,
       percentile_cont(0.95) WITHIN GROUP (ORDER BY o.delay_seconds)::int AS p95_delay_s,
       round(100.0 * count(*) FILTER (WHERE o.delay_seconds > 300) / count(*), 1)
           AS pct_late_5min
FROM _obs o
WHERE o.delay_source <> 'unknown' AND o.hour_of_day IS NOT NULL
GROUP BY 1, 2, 3;
CREATE UNIQUE INDEX uq_route_punctuality_hourly
    ON route_punctuality_hourly (city, route_id, hour_of_day);


-- The delay distribution, bucketed. Drawn as a histogram, and the reason the
-- median alone is not enough: the shape is asymmetric and the tail is long.
DROP TABLE IF EXISTS delay_histogram;
CREATE TABLE delay_histogram AS
SELECT city,
       width_bucket(delay_seconds, -300, 900, 20) AS bucket,
       -- Bucket 0 is everything below -300s, bucket 21 everything above 900s.
       count(*) AS n
FROM _obs
WHERE delay_source <> 'unknown'
GROUP BY 1, 2;
CREATE UNIQUE INDEX uq_delay_histogram ON delay_histogram (city, bucket);

ANALYZE network_summary;
ANALYZE route_punctuality;
ANALYZE route_punctuality_hourly;
ANALYZE delay_histogram;
DROP TABLE IF EXISTS _obs;

\echo 'built:'
SELECT (SELECT count(*) FROM network_summary)         AS summary_rows,
       (SELECT count(*) FROM route_punctuality)       AS line_rows,
       (SELECT count(*) FROM route_punctuality_hourly) AS hourly_rows,
       (SELECT count(*) FROM delay_histogram)         AS histogram_rows;
