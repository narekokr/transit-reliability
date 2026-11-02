-- ============================================
-- Transit Reliability Database — Schema v1
-- Run this on a fresh PostgreSQL 15+ database
-- ============================================

-- Step 0: Create the database (run this separately if needed)
-- CREATE DATABASE transitdb;

-- Step 1: Extensions
CREATE EXTENSION IF NOT EXISTS postgis;
-- CREATE EXTENSION IF NOT EXISTS timescaledb;  -- uncomment later when you move to Supabase/Neon

-- ============================================
-- STATIC GTFS TABLES (loaded from the zip)
-- ============================================

CREATE TABLE IF NOT EXISTS agencies (
    agency_id       TEXT PRIMARY KEY,
    agency_name     TEXT NOT NULL,
    agency_url      TEXT,
    agency_timezone TEXT
);

CREATE TABLE IF NOT EXISTS routes (
    route_id         TEXT PRIMARY KEY,
    agency_id        TEXT REFERENCES agencies(agency_id),
    route_short_name TEXT,
    route_long_name  TEXT,
    route_type       INTEGER  -- 0=tram, 1=metro, 2=rail, 3=bus, 4=ferry, etc.
);

CREATE TABLE IF NOT EXISTS stops (
    stop_id    TEXT PRIMARY KEY,
    stop_name  TEXT,
    stop_lat   DOUBLE PRECISION,
    stop_lon   DOUBLE PRECISION,
    location_type INTEGER DEFAULT 0,
    parent_station TEXT
);
-- Add a geometry column for PostGIS spatial queries.
-- Plain ALTER rather than AddGeometryColumn(), which has no IF NOT EXISTS form
-- and aborts on a re-run. Since PostGIS 2.0 geometry_columns is a view over the
-- catalogs, so a typed column registers itself and needs no separate call.
ALTER TABLE stops ADD COLUMN IF NOT EXISTS geom geometry(Point, 4326);

CREATE TABLE IF NOT EXISTS trips (
    trip_id      TEXT PRIMARY KEY,
    route_id     TEXT REFERENCES routes(route_id),
    service_id   TEXT,
    trip_headsign TEXT,
    direction_id  INTEGER
);

CREATE TABLE IF NOT EXISTS stop_times (
    trip_id        TEXT REFERENCES trips(trip_id),
    arrival_time   TEXT,   -- HH:MM:SS (can be >24:00 for overnight)
    departure_time TEXT,
    stop_id        TEXT REFERENCES stops(stop_id),
    stop_sequence  INTEGER,
    PRIMARY KEY (trip_id, stop_sequence)
);

CREATE TABLE IF NOT EXISTS calendar (
    service_id TEXT PRIMARY KEY,
    monday     BOOLEAN,
    tuesday    BOOLEAN,
    wednesday  BOOLEAN,
    thursday   BOOLEAN,
    friday     BOOLEAN,
    saturday   BOOLEAN,
    sunday     BOOLEAN,
    start_date TEXT,
    end_date   TEXT
);

CREATE TABLE IF NOT EXISTS calendar_dates (
    service_id     TEXT,
    date           TEXT,
    exception_type INTEGER,
    PRIMARY KEY (service_id, date)
);

-- ============================================
-- REAL-TIME TABLE (your scraper writes here)
-- ============================================

CREATE TABLE IF NOT EXISTS stop_events (
    id              BIGSERIAL PRIMARY KEY,
    city            TEXT NOT NULL DEFAULT 'berlin',
    trip_id         TEXT NOT NULL,
    route_id        TEXT,
    stop_id         TEXT NOT NULL,
    stop_sequence   INTEGER,
    start_date      TEXT,           -- YYYYMMDD from the feed
    arrival_delay   INTEGER,        -- seconds, from GTFS-RT
    departure_delay INTEGER,        -- seconds, from GTFS-RT
    arrival_time    TIMESTAMPTZ,    -- actual arrival (from feed timestamp)
    departure_time  TIMESTAMPTZ,    -- actual departure (from feed timestamp)
    schedule_relationship INTEGER,  -- 0=SCHEDULED, 1=SKIPPED, 2=NO_DATA
    recorded_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Deduplication: only keep the latest observation per trip+stop-visit per day.
-- stop_sequence is part of the key because loop/circular routes visit the same
-- stop twice on one trip; keying on stop_id alone silently collapses the second
-- visit into the first. NULLS NOT DISTINCT (PG15+) keeps dedup working on the
-- minority of feed rows that omit stop_sequence, which would otherwise each be
-- treated as unique and accumulate duplicates without bound.
CREATE UNIQUE INDEX IF NOT EXISTS uq_stop_events_dedup
    ON stop_events (city, start_date, trip_id, stop_id, stop_sequence)
    NULLS NOT DISTINCT;

-- Query indexes — these are the ones you'll benchmark later.
--
-- (city, route_id, recorded_at) was here and was dropped on 2026-11-02. It had
-- been scanned zero times in the database's lifetime: every query that windows
-- on recorded_at also filters by route_id or stop_id, so the planner always
-- preferred route_stop or stop_time. It had bloated to 13 GB meanwhile. Read
-- the note below before adding another index that includes recorded_at.
CREATE INDEX IF NOT EXISTS idx_stop_events_stop_time
    ON stop_events (city, stop_id, recorded_at);

-- WHY AN INDEX ON recorded_at COSTS MORE THAN ITS OWN SIZE
--
-- The scraper upserts rather than inserts, and a trip is re-observed many times
-- as it runs: measured on 2026-11-02, 34 million inserts against 3.57 billion
-- updates, about 105 per row. recorded_at changes on every one of them, and
-- because recorded_at is indexed postgres cannot do the update in place (HOT) —
-- it must append a new entry to *every* index on the table. Only 3.26% of those
-- updates were HOT. The result was 81 GB of indexes over a 9.6 GB heap, 8.5x.
--
-- VACUUM reclaims the dead heap tuples but never returns index space; only a
-- REINDEX does. So each recorded_at index costs its own bloat plus a share of
-- the write amplification on all the others. Add one only when a query really
-- needs it, then check pg_stat_user_indexes.idx_scan to see if it earned it.

-- ============================================
-- LATER: uncomment to make it a TimescaleDB hypertable
-- SELECT create_hypertable('stop_events', 'recorded_at',
--     migrate_data => true,
--     if_not_exists => true
-- );
-- ============================================

-- Update stops geometry from lat/lon
UPDATE stops SET geom = ST_SetSRID(ST_MakePoint(stop_lon, stop_lat), 4326)
WHERE stop_lat IS NOT NULL AND stop_lon IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_stops_geom ON stops USING GIST (geom);
