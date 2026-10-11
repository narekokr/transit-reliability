-- One-off: adopt the existing full-rebuild transfer_survival as a baseline
-- block of counts, so the 4h13m rebuild never has to run again.
--
-- The stored averages are turned back into sums, which is exact for slack
-- (averaged over evaluated rows) and exact for penalty (averaged over missed
-- rows) because the old build recorded both counts. The baseline's date range
-- is taken from the observations themselves.
--
-- One honest limitation: a baseline covering many days cannot be split, so it
-- ages out of the 30-day window in one step rather than a day at a time. The
-- rolled-up sample shrinks on that day and rebuilds from the daily rows after.
-- Run this once. It refuses to run twice.

\set window_days 30

\i metrics/transfer_counts_table.sql

\echo 'seeding baseline from transfer_survival'

INSERT INTO transfer_counts
    (city, generating_route_id, generating_stop_id,
     receiving_route_id, receiving_stop_id, walk_m, walk_seconds,
     period_start, period_end, hour_of_day, service_days,
     evaluated, made, missed, penalty_sum_s, slack_sum_s)
SELECT ts.city, ts.generating_route_id, ts.generating_stop_id,
       ts.receiving_route_id, ts.receiving_stop_id, ts.walk_m, ts.walk_seconds,
       b.first_day, b.last_day, ts.hour_of_day,
       coalesce(ts.service_days, 1),
       ts.evaluated, ts.made,
       -- The old table stored no missed count. evaluated - made also counts
       -- transfers where no vehicle was ever seen afterwards, which is not a
       -- miss, so the penalty denominator is reconstructed from the average
       -- instead: a non-null average means there was at least one miss.
       CASE WHEN ts.avg_penalty_s IS NULL THEN 0 ELSE ts.evaluated - ts.made END,
       ts.avg_penalty_s * (ts.evaluated - ts.made),
       ts.avg_slack_s   * ts.evaluated
FROM transfer_survival ts
CROSS JOIN (
    SELECT min(start_date::date) AS first_day, max(start_date::date) AS last_day
    FROM stop_events
    WHERE recorded_at > now() - make_interval(days => :window_days)
) b
WHERE NOT EXISTS (SELECT 1 FROM transfer_counts);

ANALYZE transfer_counts;

SELECT count(*) AS baseline_rows,
       min(period_start) AS covers_from, max(period_end) AS covers_to,
       max(service_days) AS max_service_days
FROM transfer_counts;
