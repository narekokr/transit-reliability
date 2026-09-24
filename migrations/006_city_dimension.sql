-- Migration 006 — make the static tables multi-city
--
-- This is the harmonisation step the research question is actually about.
--
-- Every static GTFS table currently keys on the publisher's own identifier
-- alone: trips(trip_id), stops(stop_id), routes(route_id). Those identifiers
-- are only unique *within* one feed. Both publishers happen to use bare
-- sequential integers for trip_id:
--
--     Berlin (VBB)        277,019,136 .. 304,568,708
--     Netherlands (OVapi) 370,521,363 .. 384,866,483
--
-- They do not overlap today. That is luck, not a guarantee: both are counters
-- that advance as service is planned and are reassigned wholesale every time a
-- feed is republished. Berlin's range is climbing toward the Dutch one. Loading
-- Amsterdam against the current keys would eventually let one city's trip
-- silently overwrite the other's, and the corruption would be invisible
-- because both rows look equally valid.
--
-- So city becomes part of the identity of every static row, matching what
-- stop_events has done since the beginning.

-- A named dimension rather than a bare string, so the timezone each city's
-- schedule times are expressed in lives with the city instead of being
-- hardcoded into every view. Berlin and Amsterdam are both CET/CEST today, so
-- this changes no arithmetic - it stops the next city from being a silent bug.
CREATE TABLE IF NOT EXISTS cities (
    city      TEXT PRIMARY KEY,
    full_name TEXT NOT NULL,
    timezone  TEXT NOT NULL,
    feed_url  TEXT
);

INSERT INTO cities (city, full_name, timezone, feed_url) VALUES
    ('berlin',    'Berlin / Brandenburg (VBB)', 'Europe/Berlin',
     'https://production.gtfsrt.vbb.de/data'),
    ('amsterdam', 'Netherlands (OVapi)',        'Europe/Amsterdam',
     'https://gtfs.ovapi.nl/nl/tripUpdates.pb')
ON CONFLICT (city) DO NOTHING;

-- Views depend on the join columns about to change, so they go first and are
-- rebuilt at the end. Materialised views are rebuilt rather than refreshed.
DROP VIEW IF EXISTS v_trip_segments;
DROP VIEW IF EXISTS v_observations;
DROP VIEW IF EXISTS v_stop_events_clean;
DROP MATERIALIZED VIEW IF EXISTS mv_transfer_candidates;
DROP MATERIALIZED VIEW IF EXISTS mv_route_stops;
DROP MATERIALIZED VIEW IF EXISTS mv_route_stop_headways;

-- Everything already loaded is Berlin. DEFAULT makes this metadata-only on
-- PG11+, so it does not rewrite the 5.7M-row stop_times.
ALTER TABLE agencies       ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE routes         ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE stops          ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE trips          ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE stop_times     ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE calendar       ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE calendar_dates ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';

-- Foreign keys reference the old single-column keys, so they must be dropped
-- before the primary keys they point at can be replaced.
ALTER TABLE routes     DROP CONSTRAINT IF EXISTS routes_agency_id_fkey;
ALTER TABLE trips      DROP CONSTRAINT IF EXISTS trips_route_id_fkey;
ALTER TABLE stop_times DROP CONSTRAINT IF EXISTS stop_times_trip_id_fkey;
ALTER TABLE stop_times DROP CONSTRAINT IF EXISTS stop_times_stop_id_fkey;

ALTER TABLE agencies       DROP CONSTRAINT IF EXISTS agencies_pkey;
ALTER TABLE routes         DROP CONSTRAINT IF EXISTS routes_pkey;
ALTER TABLE stops          DROP CONSTRAINT IF EXISTS stops_pkey;
ALTER TABLE trips          DROP CONSTRAINT IF EXISTS trips_pkey;
ALTER TABLE stop_times     DROP CONSTRAINT IF EXISTS stop_times_pkey;
ALTER TABLE calendar       DROP CONSTRAINT IF EXISTS calendar_pkey;
ALTER TABLE calendar_dates DROP CONSTRAINT IF EXISTS calendar_dates_pkey;

ALTER TABLE agencies       ADD PRIMARY KEY (city, agency_id);
ALTER TABLE routes         ADD PRIMARY KEY (city, route_id);
ALTER TABLE stops          ADD PRIMARY KEY (city, stop_id);
ALTER TABLE trips          ADD PRIMARY KEY (city, trip_id);
ALTER TABLE stop_times     ADD PRIMARY KEY (city, trip_id, stop_sequence);
ALTER TABLE calendar       ADD PRIMARY KEY (city, service_id);
ALTER TABLE calendar_dates ADD PRIMARY KEY (city, service_id, date);

ALTER TABLE agencies       ADD CONSTRAINT agencies_city_fkey
    FOREIGN KEY (city) REFERENCES cities(city);
ALTER TABLE routes         ADD CONSTRAINT routes_agency_fkey
    FOREIGN KEY (city, agency_id) REFERENCES agencies(city, agency_id);
ALTER TABLE trips          ADD CONSTRAINT trips_route_fkey
    FOREIGN KEY (city, route_id)  REFERENCES routes(city, route_id);
ALTER TABLE stop_times     ADD CONSTRAINT stop_times_trip_fkey
    FOREIGN KEY (city, trip_id)   REFERENCES trips(city, trip_id);
ALTER TABLE stop_times     ADD CONSTRAINT stop_times_stop_fkey
    FOREIGN KEY (city, stop_id)   REFERENCES stops(city, stop_id);

-- The enrichment join in v_stop_events_clean filters on stop_id as well as the
-- key, so it needs its own index; the primary key alone cannot serve it.
CREATE INDEX IF NOT EXISTS idx_stop_times_lookup
    ON stop_times (city, trip_id, stop_id, stop_sequence);
CREATE INDEX IF NOT EXISTS idx_stops_city ON stops (city);
CREATE INDEX IF NOT EXISTS idx_trips_city_route ON trips (city, route_id);
