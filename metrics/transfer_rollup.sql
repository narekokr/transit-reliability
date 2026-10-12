-- Roll the stored count periods up into transfer_survival, the shape the API
-- reads. Pure aggregation over transfer_counts: no stop_events, no stop_times,
-- no lateral lookups. This is the step that used to cost four hours.
--
-- Built beside the live table and swapped in one transaction, so a request
-- arriving mid-rebuild sees the old version rather than a missing table.

\set window_days 30

-- Lower bound of the Wilson score interval for made out of evaluated, at
-- z = 1.96. Immutable and in SQL, so the planner can inline it and so every
-- number on the page still traces to a query.
CREATE OR REPLACE FUNCTION wilson_lower(made bigint, evaluated bigint,
                                        z double precision DEFAULT 1.96)
RETURNS double precision
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT CASE WHEN evaluated IS NULL OR evaluated = 0 THEN NULL ELSE
        greatest(0.0,
            ((made::float / evaluated) + z*z / (2*evaluated)
             - z * sqrt(((made::float / evaluated) * (1 - made::float / evaluated)
                         + z*z / (4*evaluated)) / evaluated))
            / (1 + z*z / evaluated))
    END
$$;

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
       -- Wilson score interval, lower bound, 95 percent. Six transfers that
       -- all worked and nine hundred that mostly did are both "reliable" by
       -- the point estimate; only this separates them. 6 of 6 lands near 61,
       -- 138 of 171 near 74. Ranking on the point estimate rewards a thin
       -- sample, which is how a night bus pair seen six times outranked a
       -- line measured all month.
       --
       -- Chosen over the normal approximation because that one misbehaves
       -- exactly where this data lives: at proportions near 1, where it gives
       -- a zero-width interval for a perfect record. (Percent signs spelled
       -- out: a literal one is read as a query parameter.)
       round((100.0 * wilson_lower(sum(made)::bigint, sum(evaluated)::bigint))::numeric, 1)  AS survival_lo_pct,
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
       round(avg(survival_lo_pct) FILTER (WHERE hour_of_day IS NULL), 2) AS mean_lo_pct,
       max(service_days) FILTER (WHERE hour_of_day IS NULL) AS max_days
FROM transfer_survival;
