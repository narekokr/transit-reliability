-- Lower bound of the Wilson score interval for `made` out of `evaluated`, at
-- z = 1.96 by default.
--
-- Shared by metrics/transfer_rollup.sql (the nightly path) and
-- metrics/journey.sql (the full-rebuild baseline), which have to produce the
-- same columns or the baseline cannot stand in for the job it is measured
-- against. One definition, included by both.
--
-- IMMUTABLE and in SQL so the planner can inline it, and so every number on
-- the page still traces to a query rather than to application code.
--
-- Chosen over the normal approximation because that one misbehaves exactly
-- where this data lives: at proportions near 1, where it gives a zero-width
-- interval for a perfect record. Six transfers that all worked and nine
-- hundred that mostly did are both "reliable" by the point estimate; only this
-- separates them. 6 of 6 lands near 61, 138 of 171 near 74.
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
