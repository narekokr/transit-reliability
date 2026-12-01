-- Observation completeness: of the departures the timetable promised on one
-- service date, how many had a vehicle observed.
--
--     psql -v ON_ERROR_STOP=1 -f metrics/observation_completeness.sql
--
-- 1. Both sides are deduplicated on (route_id, stop_id, departure_time),
--    because the static schedule holds one copy per feed republication.
-- 2. "Active on a date" needs the calendar's validity range, which
--    v_service_weekdays discards, so it is not used here.
--
-- Measured 2026-11-26 for service date 2026-11-12:
--     berlin     1,317,175 of 3,388,047 = 38.9%
--     amsterdam    138,745 of   507,595 = 27.3%
--
-- The figure is end-to-end: an absent departure may never have been published
-- by the realtime feed at all.

SET statement_timeout = '12min';
WITH d AS (SELECT DATE '2026-11-12' AS day),
active AS (
    -- dialect A: weekday flag true AND the date inside the service's range
    SELECT c.city, c.service_id
    FROM calendar c, d
    WHERE to_date(c.start_date, 'YYYYMMDD') <= d.day
      AND to_date(c.end_date,   'YYYYMMDD') >= d.day
      AND CASE EXTRACT(DOW FROM d.day)::int
            WHEN 0 THEN c.sunday    WHEN 1 THEN c.monday
            WHEN 2 THEN c.tuesday   WHEN 3 THEN c.wednesday
            WHEN 4 THEN c.thursday  WHEN 5 THEN c.friday
            ELSE c.saturday END
  EXCEPT
    -- exception_type 2 removes service on that date
    SELECT cd.city, cd.service_id
    FROM calendar_dates cd, d
    WHERE cd.date = to_char(d.day, 'YYYYMMDD') AND cd.exception_type = 2
  UNION
    -- dialect B, and additions to dialect A: type 1 adds service
    SELECT cd.city, cd.service_id
    FROM calendar_dates cd, d
    WHERE cd.date = to_char(d.day, 'YYYYMMDD') AND cd.exception_type = 1
), sched AS (
    SELECT DISTINCT t.city, t.route_id, st.stop_id, st.departure_time
    FROM stop_times st
    JOIN trips t  ON t.city = st.city AND t.trip_id = st.trip_id
    JOIN active a ON a.city = t.city  AND a.service_id = t.service_id
    WHERE st.departure_time IS NOT NULL
), obs AS (
    SELECT DISTINCT se.city, se.route_id, se.stop_id, st.departure_time
    FROM stop_events se
    JOIN stop_times st ON st.city = se.city AND st.trip_id = se.trip_id
                      AND st.stop_id = se.stop_id
                      AND st.stop_sequence = se.stop_sequence
    WHERE se.start_date = '20261112' AND st.departure_time IS NOT NULL
)
SELECT s.city,
       count(*)                                   AS scheduled,
       count(o.city)                              AS observed,
       round(100.0 * count(o.city) / count(*), 1) AS pct_observed
FROM sched s
LEFT JOIN obs o ON o.city = s.city AND o.route_id = s.route_id
               AND o.stop_id = s.stop_id AND o.departure_time = s.departure_time
GROUP BY 1 ORDER BY 1;
