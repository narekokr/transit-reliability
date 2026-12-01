-- Lower bound of the Wilson score interval for `made` out of `evaluated`
-- (z = 1.96 by default). Used by transfer_rollup.sql and journey.sql. Preferred
-- to the normal approximation, which gives a zero-width interval at
-- proportions of exactly 1.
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
