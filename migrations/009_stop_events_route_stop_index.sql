-- Migration 009 — index stop_events by (city, route_id, stop_id)
--
-- Every transfer question is "this line, at this stop", but no index answered
-- it. The existing pair are (city, route_id, recorded_at) and (city, stop_id,
-- recorded_at): either one filters on half the key and leaves the rest to a
-- recheck over millions of rows.
--
-- The consequence was not a slow query but a stalled one. Building the
-- transfer-survival staging tables had to scan all 11M stop_events and hash
-- them against 11M stop_times, which at work_mem = 16MB on a 2GB VM spills to
-- disk; one run sat in DataFileRead for 3.5 hours without finishing. With this
-- index the same build is driven from the ~20k (route, stop) pairs that
-- transfers actually involve, as index probes rather than a hash join.

CREATE INDEX IF NOT EXISTS idx_stop_events_route_stop
    ON stop_events (city, route_id, stop_id);
