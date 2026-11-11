-- Buffer Time Index — how much slack a journey needs to be reliably on time.
--
-- BTI is the ratio of the 95th-percentile travel time to the median travel
-- time over the same physical span. 1.0 means every run takes the same time;
-- 1.2 means a passenger who cannot afford to be late must allow 20% more than
-- the typical journey; above 1.5 the line is not plannable.
--
-- Four things make this harder than the definition suggests. All four are
-- handled below rather than assumed away.
--
-- 1. THE SPAN MUST BE THE SAME SPAN. A percentile over "travel times on route
--    M4" is meaningless if some trips ran five stops and others twenty. The
--    unit of observation here is therefore (route, first stop, last stop,
--    number of segments) — one physical origin-destination leg, repeated.
--
-- 2. OBSERVATION GAPS BREAK A SPAN. A trip's stops are not all observed: a
--    missed poll leaves a hole. Summing across a hole would quietly attribute
--    the missing stops' running time to one leg, inflating it. So each trip is
--    split into unbroken runs of consecutive stops (the run_key trick below)
--    and each run is its own span.
--
-- 3. THE TAIL IS PARTLY CORRUPT, AND BTI IS A TAIL STATISTIC. Measured
--    2026-11-10: 156 Berlin segments claim over an hour between two adjacent
--    stops, the worst 9.4 hours. That is 0.002% of segments and would be
--    harmless in a mean — but a leg with 40 observed trips needs only two such
--    records to decide its 95th percentile. These are stale feed records, not
--    congestion: a vehicle stops being updated and its last predicted arrival
--    is left standing.
--
--    The check is against the schedule, which we hold. Over 2026-10-25..11-07
--    every span joined to stop_times, and the observed-to-scheduled ratio had
--    a median of 1.000 in Berlin and 0.979 in Amsterdam — the timetables are
--    well calibrated — with a 99.9th percentile of 3.57 and 2.13. A span
--    taking more than three times its scheduled time is therefore past the
--    top 0.1% of the distribution, and is flagged implausible rather than
--    silently dropped: v_trip_spans keeps every row and carries the flag, so
--    the quality scorecard can count what the metric excluded.
--
-- 4. THE TWO FEEDS DO NOT HAVE THE SAME PRECISION. 88.8% of Berlin's delays
--    land on an exact whole minute, because the VBB feed quantises to 60
--    seconds, against 5.9% of Amsterdam's. Downstream, a reportable Berlin leg
--    has about 25 distinct travel times to take percentiles over; an Amsterdam
--    leg has about 107. A P95/median ratio built on 25 values is coarse, and a
--    single minute of noise moves it materially. This is not a bug to fix — it
--    is the feed's resolution — but it means a Berlin BTI and an Amsterdam BTI
--    are not measured to the same precision, and no cross-city comparison
--    should be reported without saying so. distinct_travel_times is carried
--    through to every row so the caller can see what each ratio rests on.
--
-- Travel time is `arrival at the last stop - departure from the first`, which
-- includes the dwells in between. That needs prev_departure_time, added to
-- v_trip_segments by migration 010.


-- Re-runnable: the column lists change as this evolves, and CREATE OR REPLACE
-- cannot change a view's columns. Dropped in reverse dependency order.
DROP MATERIALIZED VIEW IF EXISTS mv_od_buffer_time;
DROP VIEW IF EXISTS v_route_buffer_time;
DROP VIEW IF EXISTS v_od_buffer_time;
DROP VIEW IF EXISTS v_trip_spans;


-- ---------------------------------------------------------------------------
-- One row per unbroken run of consecutive observed stops within one trip,
-- with its scheduled counterpart beside it. Keeps everything; flags nothing
-- out.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_trip_spans AS
WITH seg AS (
    SELECT city, route_id, trip_id, start_date, stop_sequence,
           prev_stop_id, stop_id, prev_departure_time, arrival_time
    FROM v_trip_segments
    WHERE is_adjacent                      -- segment joins stop n-1 to stop n
      AND running_time IS NOT NULL
      AND NOT anomaly_running_negative     -- arrived before it left the last stop
      AND NOT anomaly_dwell_negative       -- departed before it arrived
), runs AS (
    -- stop_sequence advances by 1 inside an unbroken run, and so does
    -- row_number(), so their difference is constant within a run and changes
    -- at every gap. Grouping on it splits the trip at its holes.
    SELECT *,
           stop_sequence - row_number() OVER (
               PARTITION BY city, trip_id, start_date ORDER BY stop_sequence
           ) AS run_key
    FROM seg
), spans AS (
    SELECT
        city, route_id, trip_id, start_date,
        count(*)                                                        AS segments,
        min(stop_sequence) - 1                                          AS from_seq,
        max(stop_sequence)                                              AS to_seq,
        (array_agg(prev_stop_id        ORDER BY stop_sequence))[1]      AS from_stop_id,
        (array_agg(stop_id             ORDER BY stop_sequence DESC))[1] AS to_stop_id,
        (array_agg(prev_departure_time ORDER BY stop_sequence))[1]      AS departed_at,
        (array_agg(arrival_time        ORDER BY stop_sequence DESC))[1] AS arrived_at
    FROM runs
    GROUP BY city, route_id, trip_id, start_date, run_key
    -- Below five segments the whole-minute quantisation of the Berlin feed
    -- leaves too few distinct values for a percentile ratio to mean anything.
    -- Five is a compromise: it keeps 70% of Berlin's spans, 84% of Amsterdam's.
    HAVING count(*) >= 5
)
SELECT
    s.city, s.route_id, s.trip_id, s.start_date,
    s.segments, s.from_seq, s.to_seq,
    s.from_stop_id, s.to_stop_id,
    s.departed_at, s.arrived_at,
    extract(epoch FROM (s.arrived_at - s.departed_at))::int             AS travel_s,
    -- stop_times holds GTFS clock strings, which may exceed 24:00:00 on a trip
    -- that runs past midnight. Cast to interval, not time, or those rows wrap.
    extract(epoch FROM (nullif(btrim(b.arrival_time), '')::interval
                      - nullif(btrim(a.departure_time), '')::interval))::int
                                                                        AS sched_travel_s,
    extract(epoch FROM (s.arrived_at - s.departed_at))::int
      - extract(epoch FROM (nullif(btrim(b.arrival_time), '')::interval
                          - nullif(btrim(a.departure_time), '')::interval))::int
                                                                        AS excess_s,
    -- Past three times the schedule the record is stale, not slow. See note 3.
    (extract(epoch FROM (s.arrived_at - s.departed_at))
       > 3 * extract(epoch FROM (nullif(btrim(b.arrival_time), '')::interval
                               - nullif(btrim(a.departure_time), '')::interval))
    )                                                                   AS anomaly_implausible
FROM spans s
-- Four-column join so idx_stop_times_lookup (city, trip_id, stop_id,
-- stop_sequence) is matched on all of its columns rather than its prefix.
JOIN stop_times a ON a.city = s.city AND a.trip_id = s.trip_id
                 AND a.stop_id = s.from_stop_id AND a.stop_sequence = s.from_seq
JOIN stop_times b ON b.city = s.city AND b.trip_id = s.trip_id
                 AND b.stop_id = s.to_stop_id   AND b.stop_sequence = s.to_seq;


-- ---------------------------------------------------------------------------
-- BTI per origin-destination leg. No minimum sample is imposed — the counts
-- are exposed and is_reportable marks the rows that can carry a P95.
-- Filtering inside the view would hide how much data was thrown away.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_od_buffer_time AS
WITH agg AS (
    SELECT
        s.city, s.route_id, s.from_stop_id, s.to_stop_id, s.segments,
        count(*)                        AS trips,
        count(DISTINCT s.start_date)    AS service_days,
        count(DISTINCT s.travel_s)      AS distinct_travel_times,
        percentile_cont(0.5)  WITHIN GROUP (ORDER BY s.travel_s) AS median_s,
        percentile_cont(0.95) WITHIN GROUP (ORDER BY s.travel_s) AS p95_s,
        min(s.travel_s)                 AS min_travel_s,
        max(s.travel_s)                 AS max_travel_s,
        round(avg(s.sched_travel_s))::int AS sched_travel_s
    FROM v_trip_spans s
    WHERE NOT s.anomaly_implausible
      AND s.sched_travel_s > 0
    GROUP BY 1, 2, 3, 4, 5
)
SELECT
    a.city, a.route_id, r.route_short_name, r.route_type::int AS route_type,
    a.from_stop_id, fs.stop_name AS from_stop_name,
    a.to_stop_id,   ts.stop_name AS to_stop_name,
    a.segments, a.trips, a.service_days, a.distinct_travel_times,
    a.median_s::int                                 AS median_travel_s,
    a.p95_s::int                                    AS p95_travel_s,
    a.min_travel_s, a.max_travel_s, a.sched_travel_s,
    round((a.p95_s / nullif(a.median_s, 0))::numeric, 3)                     AS bti,
    round(((a.p95_s - a.median_s) / nullif(a.median_s, 0) * 100)::numeric, 1) AS buffer_pct,
    -- How the typical run compares with the timetable, which is a different
    -- question from BTI: a line can be reliably slow (high ratio, low BTI).
    round((a.median_s / nullif(a.sched_travel_s, 0))::numeric, 3)            AS median_vs_sched,
    -- 30 trips is the floor for a 95th percentile to be anything other than
    -- the maximum; 10 distinct travel times is the floor for the ratio not to
    -- be an artefact of the feed's 60-second rounding.
    (a.trips >= 30 AND a.distinct_travel_times >= 10)                       AS is_reportable
FROM agg a
JOIN routes r  ON r.city = a.city AND r.route_id = a.route_id
LEFT JOIN stops fs ON fs.city = a.city AND fs.stop_id = a.from_stop_id
LEFT JOIN stops ts ON ts.city = a.city AND ts.stop_id = a.to_stop_id;


-- ---------------------------------------------------------------------------
-- Route rollup. A route's BTI is the median of its reportable legs', not a
-- mean: one leg through a bottleneck should not drag the whole line.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_route_buffer_time AS
SELECT
    city, route_id, route_short_name, route_type,
    count(*)                                                            AS legs,
    sum(trips)                                                          AS trips,
    max(service_days)                                                   AS service_days,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY bti)::numeric, 3) AS bti,
    min(bti)                                                            AS bti_best_leg,
    max(bti)                                                            AS bti_worst_leg,
    round(avg(distinct_travel_times)::numeric, 1)                       AS avg_distinct_travel_times
FROM v_od_buffer_time
WHERE is_reportable
GROUP BY 1, 2, 3, 4;


-- ---------------------------------------------------------------------------
-- The same leg-level metric, precomputed. Kept deliberately identical to
-- v_od_buffer_time so evaluation axis 3 can time the two against each other —
-- on-demand view versus materialized view — over one definition.
-- Refresh after a scrape window closes, not per request.
-- ---------------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mv_od_buffer_time;
CREATE MATERIALIZED VIEW mv_od_buffer_time AS
SELECT * FROM v_od_buffer_time;

CREATE UNIQUE INDEX uq_od_buffer_time
    ON mv_od_buffer_time (city, route_id, from_stop_id, to_stop_id, segments);
CREATE INDEX idx_od_buffer_time_reportable
    ON mv_od_buffer_time (city, bti) WHERE is_reportable;
