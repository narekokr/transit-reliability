-- Migration 001
-- 1. Add schedule_relationship so SKIPPED stops (cancellations) can be
--    excluded from reliability metrics instead of counted as observations.
-- 2. Widen the dedup key to include stop_sequence, so loop routes that visit
--    the same stop twice on one trip keep both visits as distinct rows.

ALTER TABLE stop_events
    ADD COLUMN IF NOT EXISTS schedule_relationship INTEGER;

DROP INDEX IF EXISTS uq_stop_events_dedup;

CREATE UNIQUE INDEX uq_stop_events_dedup
    ON stop_events (city, start_date, trip_id, stop_id, stop_sequence)
    NULLS NOT DISTINCT;