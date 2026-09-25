-- Quick health check. Run after sourcing .env:
--     cd ~/Thesis && set -a && . ./.env && set +a && psql -f status.sql
--
-- Shorter than quality_report.sql: this answers "is collection healthy and is
-- the day actually covered", not "is the data any good".

\echo '### POLLS, LAST 24H ###'
SELECT city,
       count(*)                                              AS polls,
       count(*) FILTER (WHERE ok)                            AS ok,
       round(100.0*count(*) FILTER (WHERE ok)/count(*), 1)   AS uptime_pct,
       min(started_at)::timestamp(0)                         AS first,
       max(started_at)::timestamp(0)                         AS last
FROM ingestion_runs
WHERE started_at > now() - interval '24 hours'
GROUP BY 1 ORDER BY 1;

\echo ''
\echo '### GAPS OVER 3 MIN, LAST 24H (should be none on a server) ###'
SELECT city, started_at::timestamp(0) AS gap_start,
       round(extract(epoch FROM (next_start - started_at))/60) AS gap_minutes
FROM (
    SELECT city, started_at,
           lead(started_at) OVER (PARTITION BY city ORDER BY started_at) AS next_start
    FROM ingestion_runs WHERE started_at > now() - interval '24 hours'
) g
WHERE next_start - started_at > interval '3 minutes'
ORDER BY gap_minutes DESC LIMIT 10;

\echo ''
\echo '### WHAT HAS BEEN COLLECTED ###'
SELECT city,
       count(*)                                                             AS rows,
       count(*) FILTER (WHERE is_observed)                                  AS observations,
       count(DISTINCT start_date)                                           AS service_days,
       round(100.0*count(*) FILTER (WHERE joined_to_static)/nullif(count(*),0), 1) AS pct_joined
FROM v_stop_events_clean
GROUP BY 1 ORDER BY 1;

\echo ''
\echo '### HOUR-OF-DAY COVERAGE — the point of moving to a server ###'
-- On the laptop, 02:00-08:00 was empty and the morning peak was never seen.
-- Every hour should now have observations.
SELECT extract(hour FROM arrival_time AT TIME ZONE 'Europe/Berlin')::int AS hour,
       count(*) FILTER (WHERE city = 'berlin')    AS berlin,
       count(*) FILTER (WHERE city = 'amsterdam') AS amsterdam
FROM v_observations
GROUP BY 1 ORDER BY 1;

\echo ''
\echo '### SIZE AND GROWTH ###'
SELECT pg_size_pretty(pg_database_size(current_database())) AS db_size,
       pg_size_pretty(pg_total_relation_size('stop_events')) AS stop_events,
       pg_size_pretty(pg_total_relation_size('stop_times'))  AS static_schedule;
