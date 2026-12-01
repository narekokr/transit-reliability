-- Migration 009: index stop_events by (city, route_id, stop_id), the access
-- path of every transfer query.

CREATE INDEX IF NOT EXISTS idx_stop_events_route_stop
    ON stop_events (city, route_id, stop_id);
