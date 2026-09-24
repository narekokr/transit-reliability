-- Migration 005 — transfer candidates (Liu et al.)
--
-- Berlin, like the Columbus system Liu studied, uses an unscheduled transfer
-- policy: the static feed does not enumerate transfers, so they have to be
-- discovered geometrically. Liu's rule is any two stops within 100 m, keeping
-- unique route combinations, and where several candidates share a route pair
-- and generating stop, keeping the shortest walk.
--
-- Depends on idx_stops_geog. Without a GIST index on the geography *cast*,
-- the planner falls back to a sequential scan with ST_DWithin as a post-filter
-- and this takes eight minutes instead of under a second.

CREATE INDEX IF NOT EXISTS idx_stops_geog ON stops USING GIST ((geom::geography));

-- Which routes serve which stops. Small (~57k rows) and reused by every
-- transfer query, so it is worth materialising rather than re-deriving from
-- the 5.7M-row stop_times each time.
CREATE MATERIALIZED VIEW IF NOT EXISTS mv_route_stops AS
SELECT DISTINCT t.route_id, st.stop_id
FROM stop_times st
JOIN trips t ON t.trip_id = st.trip_id;

CREATE UNIQUE INDEX IF NOT EXISTS uq_route_stops ON mv_route_stops (route_id, stop_id);
CREATE INDEX IF NOT EXISTS idx_route_stops_stop ON mv_route_stops (stop_id);

CREATE MATERIALIZED VIEW IF NOT EXISTS mv_transfer_candidates AS
SELECT DISTINCT ON (generating_route_id, receiving_route_id, generating_stop_id)
       generating_route_id, generating_stop_id,
       receiving_route_id,  receiving_stop_id,
       walk_m,
       -- 1.2 m/s is the conventional pedestrian speed. Same-stop transfers get
       -- zero walk distance but are not instantaneous in practice; treat this
       -- as a parameter to vary in the sensitivity analysis rather than truth.
       ROUND(walk_m / 1.2)::int AS walk_seconds
FROM (
    SELECT ga.route_id AS generating_route_id, a.stop_id AS generating_stop_id,
           gb.route_id AS receiving_route_id,  b.stop_id AS receiving_stop_id,
           ROUND(ST_Distance(a.geom::geography, b.geom::geography)::numeric, 1) AS walk_m
    FROM stops a
    -- No stop_id inequality: a transfer between two routes at the SAME stop is
    -- the commonest kind (Liu's "non-walk transfer"), and direction matters,
    -- so A->B and B->A are both generated as distinct rows.
    JOIN stops b
      ON ST_DWithin(a.geom::geography, b.geom::geography, 100)
    JOIN mv_route_stops ga ON ga.stop_id = a.stop_id
    JOIN mv_route_stops gb ON gb.stop_id = b.stop_id
    WHERE ga.route_id <> gb.route_id      -- transferring to the same route is not a transfer
      AND a.geom IS NOT NULL AND b.geom IS NOT NULL
) c
ORDER BY generating_route_id, receiving_route_id, generating_stop_id, walk_m;

CREATE UNIQUE INDEX IF NOT EXISTS uq_transfer_candidates
    ON mv_transfer_candidates (generating_route_id, receiving_route_id, generating_stop_id);
CREATE INDEX IF NOT EXISTS idx_transfer_generating
    ON mv_transfer_candidates (generating_stop_id, generating_route_id);
CREATE INDEX IF NOT EXISTS idx_transfer_receiving
    ON mv_transfer_candidates (receiving_stop_id, receiving_route_id);
