-- Delay per line, one row per route per city, built on v_observations.

CREATE OR REPLACE VIEW v_route_punctuality AS
SELECT
    o.city,
    o.route_id,
    r.route_short_name,
    r.route_type::int                                            AS route_type,
    count(*)                                                     AS observations,
    count(DISTINCT o.start_date)                                 AS service_days,

    round(avg(o.delay_seconds))::int                             AS mean_delay_s,
    percentile_cont(0.5) WITHIN GROUP (ORDER BY o.delay_seconds)::int  AS median_delay_s,
    percentile_cont(0.95) WITHIN GROUP (ORDER BY o.delay_seconds)::int AS p95_delay_s,

    round(100.0*count(*) FILTER (WHERE o.delay_seconds >  300)/count(*), 1) AS pct_late_5min,
    round(100.0*count(*) FILTER (WHERE o.delay_seconds >   60)/count(*), 1) AS pct_late_1min,
    round(100.0*count(*) FILTER (WHERE o.delay_seconds <  -60)/count(*), 1) AS pct_early_1min
FROM v_observations o
JOIN routes r ON r.city = o.city AND r.route_id = o.route_id
GROUP BY 1, 2, 3, 4;


-- The same, split by hour.
CREATE OR REPLACE VIEW v_route_punctuality_hourly AS
SELECT
    o.city,
    o.route_id,
    r.route_short_name,
    extract(hour FROM o.arrival_time AT TIME ZONE c.timezone)::int AS hour_of_day,
    count(*)                                                       AS observations,
    percentile_cont(0.5)  WITHIN GROUP (ORDER BY o.delay_seconds)::int AS median_delay_s,
    percentile_cont(0.95) WITHIN GROUP (ORDER BY o.delay_seconds)::int AS p95_delay_s,
    round(100.0*count(*) FILTER (WHERE o.delay_seconds > 300)/count(*), 1) AS pct_late_5min
FROM v_observations o
JOIN routes r ON r.city = o.city AND r.route_id = o.route_id
JOIN cities c ON c.city = o.city
GROUP BY 1, 2, 3, 4;


-- Stability check: each route's service days are split into two halves and
-- their median delays compared.
CREATE OR REPLACE VIEW v_route_punctuality_stability AS
WITH per_day AS (
    SELECT o.city, o.route_id, o.start_date,
           count(*) AS n,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY o.delay_seconds) AS median_s
    FROM v_observations o
    GROUP BY 1, 2, 3
    HAVING count(*) >= 30          -- a day with a handful of sightings says nothing
), ranked AS (
    SELECT *, ntile(2) OVER (PARTITION BY city, route_id ORDER BY start_date) AS half
    FROM per_day
)
SELECT
    city, route_id,
    count(*)                                          AS days_used,
    sum(n)                                            AS observations,
    round(avg(median_s) FILTER (WHERE half = 1))::int AS first_half_median_s,
    round(avg(median_s) FILTER (WHERE half = 2))::int AS second_half_median_s,
    abs(round(avg(median_s) FILTER (WHERE half = 1))
      - round(avg(median_s) FILTER (WHERE half = 2)))::int AS disagreement_s
FROM ranked
GROUP BY 1, 2
HAVING count(*) >= 2;
