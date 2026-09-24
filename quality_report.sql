-- Data quality scorecard. Run any time: psql -d transitdb -f quality_report.sql
-- Every number here traces to a single query, per the thesis constraint.

\echo '### 1. INGESTION HEALTH (last 24h) ###'
SELECT
    COUNT(*)                                          AS polls,
    COUNT(*) FILTER (WHERE ok)                        AS ok,
    ROUND(100.0*COUNT(*) FILTER (WHERE ok)/NULLIF(COUNT(*),0),2) AS uptime_pct,
    ROUND(AVG(fetch_ms) FILTER (WHERE ok))            AS avg_fetch_ms,
    ROUND(AVG(write_ms) FILTER (WHERE ok))            AS avg_write_ms,
    SUM(rows_written)                                 AS rows_written
FROM ingestion_runs
WHERE started_at > now() - interval '24 hours';

\echo ''
\echo '### 2. COVERAGE GAPS (polls more than 3 min apart = lost observations) ###'
SELECT started_at AS gap_start, next_start AS gap_end,
       ROUND(EXTRACT(EPOCH FROM (next_start - started_at))/60) AS gap_minutes
FROM (
    SELECT started_at, LEAD(started_at) OVER (ORDER BY started_at) AS next_start
    FROM ingestion_runs WHERE started_at > now() - interval '24 hours'
) g
WHERE next_start - started_at > interval '3 minutes'
ORDER BY gap_minutes DESC LIMIT 10;

\echo ''
\echo '### 3. STATIC GTFS FRESHNESS (refresh before cal_end) ###'
SELECT MIN(start_date) AS cal_start, MAX(end_date) AS cal_end,
       to_char(now(),'YYYYMMDD') AS today,
       (MAX(end_date)::date - now()::date) AS days_of_validity_left
FROM calendar;

\echo ''
\echo '### 4. STATIC<->REALTIME JOIN RATE (drops when static GTFS goes stale) ###'
SELECT
    COUNT(*)                                                        AS rows,
    ROUND(100.0*COUNT(*) FILTER (WHERE joined_to_static)/NULLIF(COUNT(*),0),2) AS pct_joined
FROM v_stop_events_clean
WHERE recorded_at > now() - interval '24 hours';

\echo ''
\echo '### 5. OBSERVATIONS vs UNRESOLVED PREDICTIONS ###'
SELECT
    COUNT(*) FILTER (WHERE is_observed)     AS observations,
    COUNT(*) FILTER (WHERE NOT is_observed) AS still_predictions,
    ROUND(100.0*COUNT(*) FILTER (WHERE is_observed)/NULLIF(COUNT(*),0),1) AS pct_observed
FROM v_stop_events_clean
WHERE recorded_at > now() - interval '24 hours';

\echo ''
\echo '### 6. DELAY PROVENANCE (observed rows only) ###'
SELECT delay_source, COUNT(*),
       ROUND(100.0*COUNT(*)/SUM(COUNT(*)) OVER (),1) AS pct
FROM v_observations
WHERE recorded_at > now() - interval '24 hours'
GROUP BY 1 ORDER BY 2 DESC;

\echo ''
\echo '### 7. ANOMALIES (Wu et al. checks) ###'
SELECT
    COUNT(*) FILTER (WHERE delay_seconds < -600)  AS early_over_10min,
    COUNT(*) FILTER (WHERE delay_seconds > 7200)  AS late_over_2h,
    COUNT(*) FILTER (WHERE arrival_time > departure_time) AS arrives_after_departs,
    COUNT(*) FILTER (WHERE NOT joined_to_static)  AS no_static_match
FROM v_stop_events_clean
WHERE recorded_at > now() - interval '24 hours';

\echo ''
\echo '### 7b. MONOTONICITY ANOMALIES (Wu rule-based inference) ###'
-- Times must strictly advance along a trip. A negative running time means the
-- vehicle reached stop n before leaving stop n-1; a negative dwell means it
-- departed before it arrived. Both are impossible and both occur in this feed.
SELECT
    COUNT(running_time)                                    AS measurable_segments,
    COUNT(*) FILTER (WHERE anomaly_running_negative)       AS negative_running,
    ROUND(100.0*COUNT(*) FILTER (WHERE anomaly_running_negative)
          /NULLIF(COUNT(running_time),0), 2)               AS pct_negative_running,
    COUNT(*) FILTER (WHERE anomaly_dwell_negative)         AS negative_dwell,
    COUNT(*) FILTER (WHERE NOT is_adjacent)                AS non_adjacent_gaps
FROM v_trip_segments
WHERE recorded_at > now() - interval '24 hours';

\echo ''
\echo '### 8. CANCELLATIONS excluded from metrics ###'
SELECT schedule_relationship, COUNT(*) FROM stop_events
WHERE recorded_at > now() - interval '24 hours'
  AND schedule_relationship IS NOT NULL
GROUP BY 1 ORDER BY 1;
