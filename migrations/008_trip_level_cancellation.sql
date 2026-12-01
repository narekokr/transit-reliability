-- Migration 008: capture trip-level cancellation.
--
-- GTFS-RT carries schedule_relationship on the trip and on each stop. VBB
-- marks a cancelled trip CANCELED and leaves its stops SCHEDULED; OVapi also
-- marks the stops SKIPPED. Only the stop-level flag was stored, so cancelled
-- Berlin trips were counted as having run.
--
-- NULL means the row predates this migration.

ALTER TABLE stop_events
    ADD COLUMN IF NOT EXISTS trip_schedule_relationship INTEGER;

COMMENT ON COLUMN stop_events.trip_schedule_relationship IS
    'GTFS-RT TripDescriptor.schedule_relationship: 0=SCHEDULED, 1=ADDED, '
    '2=UNSCHEDULED, 3=CANCELED, 5=DUPLICATED, 6=DELETED. NULL = pre-migration.';

-- Partial index over the cancelled rows only.
CREATE INDEX IF NOT EXISTS idx_stop_events_trip_cancelled
    ON stop_events (city, start_date, trip_id)
    WHERE trip_schedule_relationship IN (3, 6);

CREATE OR REPLACE VIEW v_stop_events_clean AS
SELECT
    se.id, se.city, se.trip_id, se.route_id, se.stop_id, se.stop_sequence,
    se.start_date, se.arrival_time, se.departure_time, se.recorded_at,

    ((se.start_date::date + st.arrival_time::interval)
        AT TIME ZONE ct.timezone)                    AS scheduled_arrival,

    COALESCE(
        se.arrival_delay,
        EXTRACT(EPOCH FROM (se.arrival_time
            - ((se.start_date::date + st.arrival_time::interval)
                AT TIME ZONE ct.timezone)))::int
    )                                                AS delay_seconds,

    CASE
        WHEN se.arrival_delay IS NOT NULL           THEN 'feed'
        WHEN st.trip_id IS NOT NULL
         AND se.arrival_time IS NOT NULL            THEN 'derived'
        ELSE 'unknown'
    END                                              AS delay_source,

    (st.trip_id IS NOT NULL)                         AS joined_to_static,
    (se.arrival_time IS NOT NULL
     AND se.arrival_time <= se.recorded_at)          AS is_observed

FROM stop_events se
JOIN cities ct ON ct.city = se.city
LEFT JOIN stop_times st
       ON st.city          = se.city
      AND st.trip_id       = se.trip_id
      AND st.stop_id       = se.stop_id
      AND st.stop_sequence = se.stop_sequence
-- Stop level: 0 = SCHEDULED, 1 = SKIPPED, 2 = NO_DATA.
WHERE se.schedule_relationship = 0
-- Trip level: drop cancelled trips. COALESCE keeps pre-migration rows.
  AND COALESCE(se.trip_schedule_relationship, 0) NOT IN (3, 6);
