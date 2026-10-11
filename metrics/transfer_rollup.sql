-- Roll the stored count periods up into transfer_survival, the shape the API
-- reads. Pure aggregation over transfer_counts: no stop_events, no stop_times,
-- no lateral lookups. This is the step that used to cost four hours.
--
-- Built beside the live table and swapped in one transaction, so a request
-- arriving mid-rebuild sees the old version rather than a missing table.

\set window_days 30

DROP TABLE IF EXISTS transfer_survival_next;
CREATE TABLE transfer_survival_next AS
SELECT city, generating_route_id, generating_stop_id,
       receiving_route_id, receiving_stop_id,
       max(walk_m) AS walk_m, max(walk_seconds) AS walk_seconds,
       hour_of_day,
       sum(evaluated)                                            AS evaluated,
       sum(made)                                                 AS made,
       sum(missed)                                               AS missed,
       round(100.0 * sum(made) / nullif(sum(evaluated), 0), 1)    AS survival_pct,
       round(sum(penalty_sum_s) / nullif(sum(missed), 0))         AS avg_penalty_s,
       round(sum(slack_sum_s)   / nullif(sum(evaluated), 0))      AS avg_slack_s,
       sum(service_days)::int                                    AS service_days
FROM transfer_counts
WHERE period_end >= current_date - :window_days
GROUP BY city, generating_route_id, generating_stop_id,
         receiving_route_id, receiving_stop_id, hour_of_day
HAVING sum(evaluated) >= 1;

CREATE UNIQUE INDEX uq_transfer_survival_next
    ON transfer_survival_next (city, generating_route_id, generating_stop_id,
                               receiving_route_id, receiving_stop_id, hour_of_day)
    NULLS NOT DISTINCT;
CREATE INDEX idx_transfer_survival_next_from
    ON transfer_survival_next (city, generating_stop_id);
CREATE INDEX idx_transfer_survival_next_to
    ON transfer_survival_next (city, receiving_stop_id);
ANALYZE transfer_survival_next;

BEGIN;
DROP TABLE IF EXISTS transfer_survival;
ALTER TABLE transfer_survival_next RENAME TO transfer_survival;
ALTER INDEX uq_transfer_survival_next      RENAME TO uq_transfer_survival;
ALTER INDEX idx_transfer_survival_next_from RENAME TO idx_transfer_survival_from;
ALTER INDEX idx_transfer_survival_next_to   RENAME TO idx_transfer_survival_to;
COMMIT;

SELECT count(*) FILTER (WHERE hour_of_day IS NULL)     AS pair_totals,
       count(*) FILTER (WHERE hour_of_day IS NOT NULL) AS hourly_rows,
       round(avg(survival_pct) FILTER (WHERE hour_of_day IS NULL), 2) AS mean_pct,
       max(service_days) FILTER (WHERE hour_of_day IS NULL) AS max_days
FROM transfer_survival;
