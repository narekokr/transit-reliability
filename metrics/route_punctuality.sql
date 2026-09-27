-- Which lines run late, and by how much.
--
-- Built on v_observations, so cancelled trips, skipped stops and rows with no
-- recoverable delay are already excluded. One row per route per city.
--
-- Read the median and p95 together. The median says what a typical journey
-- feels like; p95 says how bad the bad days are, and that is what makes a line
-- feel unreliable even when it is usually fine.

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


-- Same thing split by hour, because a line that is fine off-peak and hopeless
-- at 08:00 averages out to "slightly late" and the average hides the problem.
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


-- Does the answer hold up, or is it noise?
--
-- Splits each route's observations by service day into two halves and compares
-- the median delay of one against the other. A route whose lateness is real
-- should land in roughly the same place on different days. A route where the
-- two halves disagree wildly is being driven by one bad afternoon, not by a
-- pattern, no matter how confident the headline number looks.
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
