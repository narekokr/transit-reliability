-- Migration 006: make the static tables multi-city.
--
-- Publisher identifiers are unique only within one feed, and both publishers
-- use sequential integers for trip_id. city becomes part of the key of every
-- static table, as it already is in stop_events.

-- The city dimension holds the timezone each city's schedule times are in.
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

-- Dependent views are dropped first and rebuilt in migration 007.
DROP VIEW IF EXISTS v_trip_segments;
DROP VIEW IF EXISTS v_observations;
DROP VIEW IF EXISTS v_stop_events_clean;
DROP MATERIALIZED VIEW IF EXISTS mv_transfer_candidates;
DROP MATERIALIZED VIEW IF EXISTS mv_route_stops;
DROP MATERIALIZED VIEW IF EXISTS mv_route_stop_headways;

-- Everything already loaded is Berlin.
ALTER TABLE agencies       ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE routes         ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE stops          ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE trips          ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE stop_times     ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE calendar       ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';
ALTER TABLE calendar_dates ADD COLUMN IF NOT EXISTS city TEXT NOT NULL DEFAULT 'berlin';

-- Foreign keys go first; they reference the keys being replaced.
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

-- Lookup index for the enrichment join in v_stop_events_clean.
CREATE INDEX IF NOT EXISTS idx_stop_times_lookup
    ON stop_times (city, trip_id, stop_id, stop_sequence);
CREATE INDEX IF NOT EXISTS idx_stops_city ON stops (city);
CREATE INDEX IF NOT EXISTS idx_trips_city_route ON trips (city, route_id);
