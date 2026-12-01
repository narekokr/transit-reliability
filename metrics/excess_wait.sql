-- Excess Wait Time: EWT = AWT - SWT, the waiting a turn-up-and-go passenger
-- suffers beyond what the timetable implies. Both terms use the same
-- length-weighted estimator over headways H:
--
--     AWT = sum(H^2) / (2 * sum(H))
--
-- What the views below have to handle:
--
-- 1. A missed observation merges two headways into one, and the statistic is
--    quadratic. The chain is therefore built over every trip the feed named
--    at a stop, in scheduled order, each labelled observed / cancelled /
--    skipped / unresolved. A gap is usable only when nothing unresolved lies
--    between its two observed vehicles.
-- 2. A cancellation is real waiting, so a gap that spans one is kept. VBB
--    marks the trip CANCELED and leaves its stops SCHEDULED; OVapi also marks
--    the stops SKIPPED. Both are read.
-- 3. The static schedule holds one copy per republication, so SWT is computed
--    from the scheduled times of the trips the feed actually named, which all
--    come from one copy. mv_route_stop_headways does not pick a copy and is
--    not used here.
-- 4. One route_id and stop_id cover both directions; direction_id is part of
--    every key.
-- 5. A gap is assigned to the hour containing its midpoint, on both the
--    observed and the scheduled side.
-- 6. VBB rounds delays to 60 s, so Berlin headways are whole minutes.
--    distinct_headways is carried on every row.
-- 7. A declared cancellation cannot always be told from a trip the scraper
--    never saw, because the upsert keeps only the latest state. Both readings
--    are reported: ewt_min counts such a gap, ewt_strict_min refuses it.
--
-- Limitation: prune.py deletes unresolved predictions older than three days,
-- so on older service days some merged gaps pass as clean. sched_headway_s is
-- carried on every pair to bound this.


-- Re-runnable: dropped in reverse dependency order.
DROP MATERIALIZED VIEW IF EXISTS mv_stop_hour_ewt;
DROP VIEW IF EXISTS v_route_ewt;
DROP VIEW IF EXISTS v_stop_hour_ewt;
DROP VIEW IF EXISTS v_stop_hour_timetable;
DROP VIEW IF EXISTS v_stop_headways;
DROP MATERIALIZED VIEW IF EXISTS mv_stop_departure_chain;
DROP VIEW IF EXISTS v_stop_departure_chain;
DROP MATERIALIZED VIEW IF EXISTS mv_sched_stop_headways;
DROP VIEW IF EXISTS v_sched_stop_headways;


-- 1. Every trip the feed named at a stop, in scheduled order, with its status.
--    Source for both SWT and AWT.
CREATE OR REPLACE VIEW v_stop_departure_chain AS
SELECT
    se.city, se.route_id, se.stop_id, t.direction_id, se.start_date,
    se.trip_id, se.stop_sequence,
    CASE extract(dow FROM se.start_date::date)::int
         WHEN 0 THEN 'sunday' WHEN 6 THEN 'saturday' ELSE 'weekday'
    END                                                            AS day_type,
    -- GTFS times run past 24:00:00, so cast to interval, not time.
    ((se.start_date::date + nullif(btrim(st.departure_time), '')::interval)
        AT TIME ZONE ct.timezone)                                  AS sched_dep,
    -- Fall back to the arrival where only one of the two is present.
    coalesce(se.departure_time, se.arrival_time)                   AS actual_dep,
    ct.timezone,
    CASE
        -- Trip-level first: VBB signals cancellation only there (migration 008).
        WHEN coalesce(se.trip_schedule_relationship, 0) IN (3, 6) THEN 'cancelled'
        WHEN se.schedule_relationship = 1                         THEN 'skipped'
        -- Observed: a later poll saw the vehicle after it had passed.
        WHEN se.arrival_time IS NOT NULL
         AND se.arrival_time <= se.recorded_at
         AND coalesce(se.departure_time, se.arrival_time) IS NOT NULL
                                                                  THEN 'observed'
        ELSE 'unresolved'
    END                                                            AS status
FROM stop_events se
JOIN cities ct ON ct.city = se.city
JOIN trips t   ON t.city = se.city AND t.trip_id = se.trip_id
-- Four-column join to match idx_stop_times_lookup in full.
JOIN stop_times st ON st.city          = se.city
                  AND st.trip_id       = se.trip_id
                  AND st.stop_id       = se.stop_id
                  AND st.stop_sequence = se.stop_sequence
WHERE nullif(btrim(st.departure_time), '') IS NOT NULL
  AND nullif(btrim(se.route_id), '') IS NOT NULL
  AND nullif(btrim(se.stop_id), '')  IS NOT NULL;

-- Materialised and indexed on the window specification (partition columns,
-- then ORDER BY columns) so the window passes below read it in order and a
-- filter on city and day becomes an index range scan.
CREATE MATERIALIZED VIEW mv_stop_departure_chain AS
SELECT * FROM v_stop_departure_chain;

CREATE INDEX idx_stop_departure_chain_window
    ON mv_stop_departure_chain
       (city, route_id, stop_id, direction_id, start_date, sched_dep, trip_id);


-- 2. Scheduled headways and SWT per stop-hour, over every row of the chain
--    regardless of status. Also the high-frequency gate (headway <= 10 min).
CREATE OR REPLACE VIEW v_stop_hour_timetable AS
WITH gaps AS (
    SELECT city, route_id, stop_id, direction_id, day_type, start_date, timezone,
           lag(sched_dep) OVER w AS prev_sched_dep,
           sched_dep
    FROM mv_stop_departure_chain
    WINDOW w AS (PARTITION BY city, route_id, stop_id, direction_id, start_date
                 ORDER BY sched_dep, trip_id)
), g AS (
    SELECT city, route_id, stop_id, direction_id, day_type,
           extract(epoch FROM (sched_dep - prev_sched_dep))::int    AS gap_s,
           -- Midpoint of the gap, local time.
           extract(hour FROM (prev_sched_dep
                              + (sched_dep - prev_sched_dep) / 2)
                             AT TIME ZONE timezone)::int            AS hour_of_day
    FROM gaps
    WHERE prev_sched_dep IS NOT NULL
      -- Two departures at the same second are not a headway.
      AND sched_dep > prev_sched_dep
)
SELECT
    city, route_id, stop_id, direction_id, day_type, hour_of_day,
    count(*)                                                       AS sched_gaps,
    -- SWT. Cast to numeric before squaring to avoid integer overflow.
    round(sum(gap_s::numeric * gap_s) / nullif(2 * sum(gap_s), 0) / 60, 3)
                                                                   AS swt_min,
    round((avg(gap_s) / 60.0)::numeric, 2)                         AS mean_sched_headway_min,
    round((percentile_cont(0.5) WITHIN GROUP (ORDER BY gap_s) / 60.0)::numeric, 2)
                                                                   AS median_sched_headway_min,
    (percentile_cont(0.5) WITHIN GROUP (ORDER BY gap_s) <= 600)    AS is_high_frequency
FROM g
GROUP BY 1, 2, 3, 4, 5, 6;


-- 3. Consecutive observed departures, with flags for whether the gap is
--    usable. Nothing is filtered here.
CREATE OR REPLACE VIEW v_stop_headways AS
-- NOT MATERIALIZED so filters reach idx_stop_departure_chain_window.
WITH chained AS NOT MATERIALIZED (
    SELECT c.*,
           -- Running count of observed rows: k for the k-th observed vehicle and
           -- for every non-observed row between it and the next.
           count(*) FILTER (WHERE status = 'observed') OVER (
               PARTITION BY city, route_id, stop_id, direction_id, start_date
               ORDER BY sched_dep, trip_id
               ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
           ) AS obs_rank
    FROM mv_stop_departure_chain c
), between_obs AS (
    SELECT city, route_id, stop_id, direction_id, start_date, obs_rank,
           count(*) FILTER (WHERE status = 'unresolved')             AS unresolved_between,
           count(*) FILTER (WHERE status IN ('cancelled', 'skipped')) AS cancelled_between
    FROM chained
    WHERE status <> 'observed'
    GROUP BY 1, 2, 3, 4, 5, 6
), pairs AS (
    SELECT city, route_id, stop_id, direction_id, start_date, day_type, timezone,
           trip_id, sched_dep, actual_dep, obs_rank,
           lag(trip_id)    OVER w AS prev_trip_id,
           lag(sched_dep)  OVER w AS prev_sched_dep,
           lag(actual_dep) OVER w AS prev_actual_dep,
           lag(obs_rank)   OVER w AS prev_obs_rank
    FROM chained
    WHERE status = 'observed'
    WINDOW w AS (PARTITION BY city, route_id, stop_id, direction_id, start_date
                 ORDER BY sched_dep, trip_id)
)
SELECT
    p.city, p.route_id, p.stop_id, p.direction_id, p.start_date, p.day_type,
    p.prev_trip_id, p.trip_id,
    p.prev_actual_dep, p.actual_dep,
    extract(epoch FROM (p.actual_dep - p.prev_actual_dep))::int    AS headway_s,
    -- Scheduled span between the same two trips.
    extract(epoch FROM (p.sched_dep - p.prev_sched_dep))::int      AS sched_headway_s,
    -- Hour of the gap's midpoint, local time.
    extract(hour FROM (p.prev_actual_dep
                       + (p.actual_dep - p.prev_actual_dep) / 2)
                      AT TIME ZONE p.timezone)::int                AS hour_of_day,
    coalesce(b.unresolved_between, 0)                              AS unresolved_between,
    coalesce(b.cancelled_between, 0)                               AS cancelled_between,
    -- Clean: nothing unresolved between the two vehicles. Cancellations
    -- are allowed.
    (coalesce(b.unresolved_between, 0) = 0)                        AS is_clean,
    -- Strict: no cancellations between them either.
    (coalesce(b.unresolved_between, 0) = 0
     AND coalesce(b.cancelled_between, 0) = 0)                     AS is_strict,
    -- Overtaking shows up as a non-positive gap and is excluded.
    (p.actual_dep <= p.prev_actual_dep)                            AS anomaly_nonpositive
FROM pairs p
LEFT JOIN between_obs b
       ON b.city         = p.city
      AND b.route_id     = p.route_id
      AND b.stop_id      = p.stop_id
      AND b.direction_id = p.direction_id
      AND b.start_date   = p.start_date
      AND b.obs_rank     = p.prev_obs_rank
WHERE p.prev_actual_dep IS NOT NULL;


-- 4. EWT per (route, stop, direction, day type, hour). No rows are filtered;
--    is_reportable marks those that meet the sample floors.
CREATE OR REPLACE VIEW v_stop_hour_ewt AS
WITH usable AS (
    SELECT city, route_id, stop_id, direction_id, day_type, hour_of_day,
           count(*)                                   AS gaps,
           count(DISTINCT start_date)                 AS service_days,
           count(DISTINCT headway_s)                  AS distinct_headways,
           sum(headway_s)                             AS sum_h,
           sum(headway_s::numeric * headway_s)        AS sum_h2,
           max(headway_s)                             AS max_headway_s,
           count(*) FILTER (WHERE cancelled_between > 0) AS gaps_spanning_cancellations
    FROM v_stop_headways
    WHERE is_clean AND NOT anomaly_nonpositive
    GROUP BY 1, 2, 3, 4, 5, 6
), strict AS (
    -- The same sums over the strict gap set.
    SELECT city, route_id, stop_id, direction_id, day_type, hour_of_day,
           count(*)                                   AS gaps_strict,
           sum(headway_s)                             AS sum_h_strict,
           sum(headway_s::numeric * headway_s)        AS sum_h2_strict
    FROM v_stop_headways
    WHERE is_strict AND NOT anomaly_nonpositive
    GROUP BY 1, 2, 3, 4, 5, 6
), offered AS (
    SELECT city, route_id, stop_id, direction_id, day_type, hour_of_day,
           count(*) AS gaps_total
    FROM v_stop_headways
    WHERE NOT anomaly_nonpositive
    GROUP BY 1, 2, 3, 4, 5, 6
)
SELECT
    u.city, u.route_id, r.route_short_name, r.route_type::int AS route_type,
    u.stop_id, s.stop_name, u.direction_id, u.day_type, u.hour_of_day,
    u.gaps, o.gaps_total, u.service_days, u.distinct_headways,
    round(100.0 * u.gaps / nullif(o.gaps_total, 0), 1)             AS clean_gap_pct,
    -- Share of the timetabled gaps that were observed at all (clean_gap_pct
    -- is the share of observed gaps that were usable).
    round(100.0 * u.gaps / nullif(h.sched_gaps, 0), 1)             AS sched_coverage_pct,

    -- AWT in minutes.
    round(u.sum_h2 / nullif(2 * u.sum_h, 0) / 60, 3)               AS awt_min,
    h.swt_min,
    round(u.sum_h2 / nullif(2 * u.sum_h, 0) / 60 - h.swt_min, 3)   AS ewt_min,

    -- AWT if the observed service were perfectly regular.
    round((u.sum_h::numeric / u.gaps) / 120, 3)                    AS awt_if_regular_min,
    round(u.sum_h2 / nullif(2 * u.sum_h, 0) / 60
          - (u.sum_h::numeric / u.gaps) / 120, 3)                  AS irregularity_min,

    round((u.sum_h::numeric / u.gaps / 60), 2)                     AS mean_obs_headway_min,
    h.mean_sched_headway_min, h.median_sched_headway_min,
    round((u.max_headway_s / 60.0)::numeric, 1)                    AS max_headway_min,
    u.gaps_spanning_cancellations,

    st.gaps_strict,
    round(st.sum_h2_strict / nullif(2 * st.sum_h_strict, 0) / 60, 3)        AS awt_strict_min,
    round(st.sum_h2_strict / nullif(2 * st.sum_h_strict, 0) / 60 - h.swt_min, 3)
                                                                   AS ewt_strict_min,

    -- Floors: 30 gaps, and 80% of the hour's gaps clean.
    (u.gaps >= 30 AND o.gaps_total > 0
     AND u.gaps::numeric / o.gaps_total >= 0.8)                    AS is_reportable
FROM usable u
JOIN offered o USING (city, route_id, stop_id, direction_id, day_type, hour_of_day)
LEFT JOIN strict st USING (city, route_id, stop_id, direction_id, day_type, hour_of_day)
JOIN v_stop_hour_timetable h
     USING (city, route_id, stop_id, direction_id, day_type, hour_of_day)
JOIN routes r      ON r.city = u.city AND r.route_id = u.route_id
LEFT JOIN stops s  ON s.city = u.city AND s.stop_id  = u.stop_id
WHERE h.is_high_frequency;


-- 5. Route rollup: median over reportable stop-hours, unweighted.
CREATE OR REPLACE VIEW v_route_ewt AS
SELECT
    city, route_id, route_short_name, route_type, day_type,
    count(*)                                                            AS stop_hours,
    count(DISTINCT stop_id)                                             AS stops,
    sum(gaps)                                                           AS gaps,
    max(service_days)                                                   AS service_days,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY ewt_min)::numeric, 3) AS ewt_min,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY ewt_strict_min)::numeric, 3)
                                                                        AS ewt_strict_min,
    round(percentile_cont(0.9) WITHIN GROUP (ORDER BY ewt_min)::numeric, 3) AS ewt_p90_min,
    min(ewt_min)                                                        AS ewt_best_stop_hour,
    max(ewt_min)                                                        AS ewt_worst_stop_hour,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY awt_min)::numeric, 3) AS awt_min,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY swt_min)::numeric, 3) AS swt_min,
    round(avg(clean_gap_pct), 1)                                        AS avg_clean_gap_pct,
    round(avg(sched_coverage_pct), 1)                                   AS avg_sched_coverage_pct,
    round(avg(distinct_headways)::numeric, 1)                           AS avg_distinct_headways
FROM v_stop_hour_ewt
WHERE is_reportable
GROUP BY 1, 2, 3, 4, 5;


-- 6. The same stop-hour metric, materialised. Identical in definition to
--    v_stop_hour_ewt so the two can be timed against each other.
CREATE MATERIALIZED VIEW mv_stop_hour_ewt AS
SELECT * FROM v_stop_hour_ewt;

CREATE UNIQUE INDEX uq_stop_hour_ewt
    ON mv_stop_hour_ewt (city, route_id, stop_id, direction_id, day_type, hour_of_day);
CREATE INDEX idx_stop_hour_ewt_reportable
    ON mv_stop_hour_ewt (city, ewt_min) WHERE is_reportable;
