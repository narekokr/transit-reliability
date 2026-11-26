"""
API behind the Transfer Checker UI.

    uvicorn api:app --reload --port 8000

Reads the same database as everything else, via config.py, so pointing it at
the VM is a matter of PGPORT/PGPASSWORD rather than a code change.

The headline endpoint answers the question the thesis is actually about: given
that I am on line A and want line B at this station, how often does that
connection actually work, and what does it cost me when it doesn't.
"""

import os
from contextlib import contextmanager

import psycopg2
import psycopg2.extras
from fastapi import FastAPI, HTTPException, Query
from fastapi.middleware.cors import CORSMiddleware

from config import DB_URL

app = FastAPI(title="Transit Transfer Checker")

# The React dev server runs on another port, so the browser treats it as a
# different origin. Wide open is fine for something that only ever listens on
# localhost behind an SSH tunnel.
app.add_middleware(
    CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"],
)


@contextmanager
def db():
    conn = psycopg2.connect(DB_URL)
    try:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute("SET statement_timeout = '30s'")
        yield cur
    finally:
        conn.close()


@app.get("/api/cities")
def cities():
    with db() as cur:
        cur.execute("SELECT city, full_name FROM cities ORDER BY city")
        return cur.fetchall()


@app.get("/api/stations")
def stations(city: str = "berlin", q: str = Query("", min_length=0), limit: int = 20,
             scope: str = "transfers"):
    """Stations matching a search string.

    Grouped by name rather than stop_id: a passenger thinks in stations, while
    the feed thinks in platforms, and a big interchange is dozens of stop_ids.

    scope=transfers lists only stations that host a measured transfer, which is
    what the single-connection view can say anything about. scope=all lists
    every station some route serves, because a journey's endpoints need not be
    interchanges -- a terminus hosts no transfer at all and is still somewhere
    people travel to.
    """
    if scope not in ("transfers", "all"):
        raise HTTPException(400, "scope must be 'transfers' or 'all'")
    with db() as cur:
        if scope == "all":
            cur.execute(
                """
                SELECT s.stop_name,
                       min(s.stop_lat) AS lat, min(s.stop_lon) AS lon,
                       count(DISTINCT s.stop_id)      AS platforms,
                       count(DISTINCT p.route_id)     AS routes
                FROM mv_route_patterns p
                JOIN stops s ON s.city = p.city AND s.stop_id = p.stop_id
                WHERE p.city = %s AND s.stop_name ILIKE %s
                GROUP BY s.stop_name
                ORDER BY count(DISTINCT p.route_id) DESC, s.stop_name
                LIMIT %s
                """,
                (city, f"%{q}%", limit),
            )
            return cur.fetchall()
        cur.execute(
            """
            SELECT s.stop_name,
                   min(s.stop_lat) AS lat, min(s.stop_lon) AS lon,
                   count(DISTINCT tc.generating_stop_id) AS platforms,
                   count(*) AS transfer_options
            FROM mv_transfer_candidates tc
            JOIN stops s ON s.city = tc.city AND s.stop_id = tc.generating_stop_id
            WHERE tc.city = %s AND s.stop_name ILIKE %s
            GROUP BY s.stop_name
            ORDER BY count(*) DESC
            LIMIT %s
            """,
            (city, f"%{q}%", limit),
        )
        return cur.fetchall()


@app.get("/api/transfers")
def transfers(city: str = "berlin", station: str = "", limit: int = 200):
    """Line-to-line connections available at a station, with observation counts.

    Only pairs where both sides have been observed are worth offering: without
    sightings on both legs there is nothing to compute a probability from.
    """
    with db() as cur:
        cur.execute(
            """
            SELECT DISTINCT ON (rg.route_short_name, rr.route_short_name)
                   tc.generating_route_id AS from_route, rg.route_short_name AS from_line,
                   rg.route_type::int AS from_type,
                   tc.receiving_route_id  AS to_route,  rr.route_short_name AS to_line,
                   rr.route_type::int AS to_type,
                   tc.generating_stop_id AS from_stop, tc.receiving_stop_id AS to_stop,
                   tc.walk_m, tc.walk_seconds
            FROM mv_transfer_candidates tc
            JOIN stops  s  ON s.city  = tc.city AND s.stop_id  = tc.generating_stop_id
            JOIN routes rg ON rg.city = tc.city AND rg.route_id = tc.generating_route_id
            JOIN routes rr ON rr.city = tc.city AND rr.route_id = tc.receiving_route_id
            WHERE tc.city = %s AND s.stop_name = %s
            -- One chip per line pair. A big interchange has the same pair on
            -- several platforms; the shortest walk is the one a passenger
            -- would actually take.
            ORDER BY rg.route_short_name, rr.route_short_name, tc.walk_m
            LIMIT %s
            """,
            (city, station, limit),
        )
        return cur.fetchall()


# Liu et al.: a transfer is missed when the vehicle the timetable intended you
# to catch has already gone by the time you are standing at the receiving stop.
# Survival is the share that are not missed; the penalty is how long the next
# one takes to turn up.
# Liu et al.: a transfer is missed when the vehicle the timetable intended you
# to catch has already gone by the time you are standing at the receiving stop.
# Survival is the share that are not missed; the penalty is how long the next
# one takes to turn up.
#
# One pass, not two. Overall and hourly come back together via GROUPING SETS:
# running the whole computation twice doubled the cost and tipped past the
# statement timeout once the VM had a few million observations behind it.
SURVIVAL_SQL = """
WITH rec AS MATERIALIZED (
    SELECT o.start_date,
           ((o.start_date::date + st.departure_time::interval)
               AT TIME ZONE c.timezone) AS sched_dep,
           o.departure_time             AS actual_dep
    FROM v_observations o
    JOIN cities c ON c.city = o.city
    JOIN stop_times st ON st.city = o.city AND st.trip_id = o.trip_id
                      AND st.stop_id = o.stop_id AND st.stop_sequence = o.stop_sequence
    WHERE o.city = %(city)s AND o.route_id = %(r_route)s AND o.stop_id = %(r_stop)s
      AND o.departure_time IS NOT NULL
      AND o.recorded_at > now() - make_interval(days => %(days)s)
), gen AS MATERIALIZED (
    SELECT o.start_date,
           extract(hour FROM (o.arrival_time AT TIME ZONE c.timezone))::int AS hour_of_day,
           o.scheduled_arrival + make_interval(secs => %(walk_s)s) AS ready_sched,
           o.arrival_time      + make_interval(secs => %(walk_s)s) AS ready_actual
    FROM v_observations o
    JOIN cities c ON c.city = o.city
    WHERE o.city = %(city)s AND o.route_id = %(g_route)s AND o.stop_id = %(g_stop)s
      AND o.arrival_time IS NOT NULL AND o.scheduled_arrival IS NOT NULL
      AND o.recorded_at > now() - make_interval(days => %(days)s)
), joined AS (
    SELECT g.start_date, g.hour_of_day, i.actual_dep AS intended_dep, c.actual_dep AS caught_dep
    FROM gen g
    LEFT JOIN LATERAL (
        SELECT r.actual_dep FROM rec r
        WHERE r.start_date = g.start_date AND r.sched_dep >= g.ready_sched
        ORDER BY r.sched_dep LIMIT 1
    ) i ON TRUE
    LEFT JOIN LATERAL (
        SELECT r.actual_dep FROM rec r
        WHERE r.start_date = g.start_date AND r.actual_dep >= g.ready_actual
        ORDER BY r.actual_dep LIMIT 1
    ) c ON TRUE
)
SELECT grouping(hour_of_day) AS is_total,
       hour_of_day,
       count(*) FILTER (WHERE intended_dep IS NOT NULL)            AS evaluated,
       count(*) FILTER (WHERE intended_dep IS NOT NULL
                          AND caught_dep IS NOT NULL
                          AND caught_dep <= intended_dep)          AS made,
       count(*) FILTER (WHERE intended_dep IS NOT NULL
                          AND caught_dep > intended_dep)           AS missed,
       round(100.0 * count(*) FILTER (WHERE intended_dep IS NOT NULL
                          AND caught_dep IS NOT NULL
                          AND caught_dep <= intended_dep)
             / nullif(count(*) FILTER (WHERE intended_dep IS NOT NULL), 0), 1)
                                                                   AS survival_pct,
       round(avg(extract(epoch FROM (caught_dep - intended_dep)))
             FILTER (WHERE caught_dep > intended_dep))             AS avg_penalty_s,
       count(DISTINCT start_date)                                  AS service_days
FROM joined
GROUP BY GROUPING SETS ((hour_of_day), ())
ORDER BY is_total, hour_of_day
"""


@app.get("/api/survival")
def survival(city: str = "berlin", g_route: str = "", g_stop: str = "",
             r_route: str = "", r_stop: str = "", walk_s: int = 60,
             days: int = 30):
    if not all([g_route, g_stop, r_route, r_stop]):
        raise HTTPException(400, "g_route, g_stop, r_route and r_stop are required")
    args = dict(city=city, g_route=g_route, g_stop=g_stop, r_route=r_route,
                r_stop=r_stop, walk_s=walk_s, days=days)
    with db() as cur:
        # Prefer the nightly precompute: the same figure as a lookup rather
        # than a ~26s computation. It only holds pairs with at least 20
        # observed transfers, so anything thinner still falls through to the
        # live query rather than silently reporting nothing.
        cur.execute("SELECT to_regclass('public.transfer_survival') IS NOT NULL AS ok")
        if cur.fetchone()["ok"]:
            cur.execute("""
                SELECT evaluated, made, (evaluated - made) AS missed, survival_pct,
                       survival_lo_pct,
                       avg_penalty_s, service_days
                FROM transfer_survival
                WHERE hour_of_day IS NULL AND city = %(city)s
                  AND generating_route_id = %(g_route)s
                  AND generating_stop_id  = %(g_stop)s
                  AND receiving_route_id  = %(r_route)s
                  AND receiving_stop_id   = %(r_stop)s
            """, args)
            hit = cur.fetchone()
            if hit:
                cur.execute(SURVIVAL_SQL, args)   # hourly detail still live
                rows = cur.fetchall()
                hourly = [r for r in rows
                          if r["is_total"] == 0 and r["hour_of_day"] is not None]
                return {"overall": hit, "hourly": hourly,
                        "window_days": days, "source": "precomputed"}

        cur.execute(SURVIVAL_SQL, args)
        rows = cur.fetchall()
    overall = next((r for r in rows if r["is_total"] == 1), None)
    hourly = [r for r in rows if r["is_total"] == 0 and r["hour_of_day"] is not None]
    return {"overall": overall, "hourly": hourly, "window_days": days,
            "source": "live"}


# ---------------------------------------------------------------------------
# Journey search: A to B with up to two transfers, each one scored by measured
# survival.
#
# Searched from both ends and joined in the middle. Expanding two transfers
# forward means (routes at origin) x (stops downstream) x (transfers there) x
# (stops downstream again) x (transfers there), which runs to millions of
# combinations. Searching one transfer forward from the origin and one
# backward from the destination leaves two sets of a few hundred rows that
# meet on the middle route, and the whole search stays under 200ms.
#
# The survival of a two-transfer journey is the product of its two transfer
# probabilities. That assumes the two are independent, which is not strictly
# true: one delayed vehicle can cause both misses. Treat it as an upper bound
# on a joint probability, not a measurement of one. Single-transfer figures
# are measured directly and carry no such assumption.
#
# Every frontier is MATERIALIZED on purpose. Postgres estimates these CTEs at
# one to three rows where they return hundreds, and on that estimate it
# re-evaluates the inner frontier once per outer row: 21 seconds for a journey
# between two adjacent stations whose frontiers are only a few hundred rows
# each. Materializing computes each one once.
#
# Wait time is deliberately not modelled. In-vehicle time comes from the
# schedule and walking time from the transfer's distance, but how long you
# stand on the platform depends on the headway of the line you are catching,
# which is a separate measurement. The honest claim here is in-vehicle plus
# walking, labelled as such.
JOURNEY_SQL = """
WITH fwd AS MATERIALIZED (
    -- every (route, direction) leaving the origin, and every stop it then
    -- reaches, with the scheduled in-vehicle time to get there
    SELECT a.city, a.route_id, a.direction_id,
           x.stop_id AS alight, x.stop_sequence - a.stop_sequence AS hops,
           extract(epoch FROM (x.sched_arr - a.sched_dep))/60.0 AS mins
    FROM mv_route_patterns a
    JOIN stops s ON s.city = a.city AND s.stop_id = a.stop_id
                AND s.stop_name = %(origin)s
    JOIN mv_route_patterns x ON x.city = a.city AND x.route_id = a.route_id
                            AND x.direction_id = a.direction_id
                            AND x.stop_sequence > a.stop_sequence
    WHERE a.city = %(city)s
), bwd AS MATERIALIZED (
    -- mirror image: every stop from which some route reaches the destination
    SELECT e.city, e.route_id, e.direction_id,
           b.stop_id AS board, e.stop_sequence - b.stop_sequence AS hops,
           extract(epoch FROM (e.sched_arr - b.sched_dep))/60.0 AS mins
    FROM mv_route_patterns e
    JOIN stops s ON s.city = e.city AND s.stop_id = e.stop_id
                AND s.stop_name = %(dest)s
    JOIN mv_route_patterns b ON b.city = e.city AND b.route_id = e.route_id
                            AND b.direction_id = e.direction_id
                            AND b.stop_sequence < e.stop_sequence
    WHERE e.city = %(city)s
), f1 AS MATERIALIZED (
    SELECT f.city, f.route_id AS r1, f.alight AS x1, f.hops AS hops1, f.mins AS mins1,
           ts.survival_pct AS s1, ts.survival_lo_pct AS s1_lo, ts.evaluated AS n1,
           ts.walk_m AS wm1,
           (ts.walk_seconds + coalesce(ts.avg_slack_s, 0))/60.0 AS change1_mins,
           ts.receiving_route_id AS m_route, ts.receiving_stop_id AS m_board
    FROM fwd f
    JOIN transfer_survival ts ON ts.city = f.city AND ts.hour_of_day IS NULL
                             AND ts.generating_route_id = f.route_id
                             AND ts.generating_stop_id = f.alight
    WHERE ts.survival_pct IS NOT NULL AND ts.evaluated >= %(min_obs)s
      -- Changing from a line to itself is not a transfer, it is staying on
      -- the train. The candidate set contains these because two platforms of
      -- the same route sit within walking distance of each other.
      AND ts.receiving_route_id <> f.route_id
      -- A connection the timetable spaces more than half an hour apart is not
      -- a journey option, and it drags survival upward: pairs with over an
      -- hour of slack average 99.0 survival against 90.5 for those under ten
      -- minutes, because you cannot miss a vehicle that leaves much later.
      -- (Percent signs are spelled out: a literal one here would be read as a
      -- query parameter.)
      AND coalesce(ts.avg_slack_s, 0) <= %(max_slack_s)s
), pre AS MATERIALIZED (
    SELECT b.city, ts.generating_route_id AS m_route, ts.generating_stop_id AS m_alight,
           ts.survival_pct AS s2, ts.survival_lo_pct AS s2_lo, ts.evaluated AS n2,
           ts.walk_m AS wm2,
           (ts.walk_seconds + coalesce(ts.avg_slack_s, 0))/60.0 AS change2_mins,
           b.route_id AS r3, b.hops AS hops3, b.mins AS mins3
    FROM bwd b
    JOIN transfer_survival ts ON ts.city = b.city AND ts.hour_of_day IS NULL
                             AND ts.receiving_route_id = b.route_id
                             AND ts.receiving_stop_id = b.board
    WHERE ts.survival_pct IS NOT NULL AND ts.evaluated >= %(min_obs)s
      AND ts.generating_route_id <> b.route_id
      AND coalesce(ts.avg_slack_s, 0) <= %(max_slack_s)s
), direct AS (
    SELECT 0 AS transfers, f.route_id AS r1,
           NULL::text AS x1, NULL::text AS r2, NULL::text AS x2, NULL::text AS r3,
           100.0::numeric AS survival, NULL::numeric AS survival_lo,
           NULL::bigint AS min_obs,
           f.hops, f.mins AS ride_mins, 0::numeric AS walk_m,
           0::numeric AS change_mins,
           -- Minutes into the journey at which each later line is boarded,
           -- so the hour filter can ask whether that line is running by then
           -- rather than only whether it runs at the departure hour.
           NULL::numeric AS board2_mins, NULL::numeric AS board3_mins
    FROM fwd f
    JOIN stops sd ON sd.city = f.city AND sd.stop_id = f.alight
                 AND sd.stop_name = %(dest)s
), one AS (
    SELECT 1 AS transfers, f.r1, f.x1, b.route_id AS r2,
           NULL::text AS x2, NULL::text AS r3,
           f.s1 AS survival, f.s1_lo AS survival_lo, f.n1 AS min_obs,
           f.hops1 + b.hops AS hops, f.mins1 + b.mins AS ride_mins,
           f.wm1 AS walk_m, f.change1_mins AS change_mins,
           f.mins1 + f.change1_mins AS board2_mins, NULL::numeric AS board3_mins
    FROM f1 f
    JOIN bwd b ON b.city = f.city AND b.route_id = f.m_route AND b.board = f.m_board
), two AS (
    SELECT 2 AS transfers, f.r1, f.x1, f.m_route AS r2, p.m_alight AS x2, p.r3,
           round(f.s1 * p.s2 / 100.0, 1) AS survival,
           round(f.s1_lo * p.s2_lo / 100.0, 1) AS survival_lo,
           least(f.n1, p.n2) AS min_obs,
           f.hops1 + (mx.stop_sequence - mb.stop_sequence) + p.hops3 AS hops,
           f.mins1 + extract(epoch FROM (mx.sched_arr - mb.sched_dep))/60.0
                   + p.mins3 AS ride_mins,
           f.wm1 + p.wm2 AS walk_m,
           f.change1_mins + p.change2_mins AS change_mins,
           f.mins1 + f.change1_mins AS board2_mins,
           f.mins1 + f.change1_mins
             + extract(epoch FROM (mx.sched_arr - mb.sched_dep))/60.0
             + p.change2_mins AS board3_mins
    FROM f1 f
    JOIN pre p ON p.city = f.city AND p.m_route = f.m_route
               AND p.r3 <> f.r1
    -- The middle route has to actually run from where you board it to where
    -- you leave it, in that order, in one direction. Without this check the
    -- two frontiers join on route identity alone and invent journeys that
    -- ride a line backwards.
    JOIN mv_route_patterns mb ON mb.city = f.city AND mb.route_id = f.m_route
                             AND mb.stop_id = f.m_board
    JOIN mv_route_patterns mx ON mx.city = f.city AND mx.route_id = f.m_route
                             AND mx.stop_id = p.m_alight
                             AND mx.direction_id = mb.direction_id
                             AND mx.stop_sequence > mb.stop_sequence
), all_j AS (
    SELECT * FROM direct
    UNION ALL SELECT * FROM one
    UNION ALL SELECT * FROM two
), timed AS (
    -- Keep only journeys whose lines are running when you would need them.
    -- Without this the search answers "what connects these stations, ever",
    -- and a night bus pair wins on scheduled time against lines that actually
    -- run at nine in the morning. Each leg is checked at the hour it would be
    -- boarded, not at the departure hour, so a journey that crosses into the
    -- small hours is judged on where it ends up.
    SELECT j.* FROM all_j j
    WHERE %(hour)s::int IS NULL
       OR (EXISTS (SELECT 1 FROM mv_route_hours h
                   WHERE h.city = %(city)s AND h.route_id = j.r1
                     AND h.hour_of_day = %(hour)s::int)
       AND (j.r2 IS NULL OR EXISTS (
                   SELECT 1 FROM mv_route_hours h
                   WHERE h.city = %(city)s AND h.route_id = j.r2
                     AND h.hour_of_day =
                         mod((%(hour)s::int * 60 + j.board2_mins)::int / 60, 24)))
       AND (j.r3 IS NULL OR EXISTS (
                   SELECT 1 FROM mv_route_hours h
                   WHERE h.city = %(city)s AND h.route_id = j.r3
                     AND h.hour_of_day =
                         mod((%(hour)s::int * 60 + j.board3_mins)::int / 60, 24))))
), named AS (
    -- One row per distinct sequence of lines. A big interchange offers the
    -- same line pair on several platforms, and a passenger choosing between
    -- them is choosing between identical journeys.
    SELECT DISTINCT ON (j.transfers, r1.route_short_name,
                        r2.route_short_name, r3.route_short_name)
           j.transfers,
           r1.route_short_name AS line1, r1.route_type::int AS type1,
           s1.stop_name       AS change1,
           r2.route_short_name AS line2, r2.route_type::int AS type2,
           s2.stop_name       AS change2,
           r3.route_short_name AS line3, r3.route_type::int AS type3,
           j.survival, j.survival_lo, j.min_obs, j.hops,
           round(j.ride_mins)                 AS ride_mins,
           round(j.change_mins)               AS change_mins,
           round(j.walk_m)                    AS walk_m,
           round(j.ride_mins + j.change_mins) AS total_mins
    FROM timed j
    JOIN routes r1      ON r1.city = %(city)s AND r1.route_id = j.r1
    LEFT JOIN routes r2 ON r2.city = %(city)s AND r2.route_id = j.r2
    LEFT JOIN routes r3 ON r3.city = %(city)s AND r3.route_id = j.r3
    LEFT JOIN stops  s1 ON s1.city = %(city)s AND s1.stop_id  = j.x1
    LEFT JOIN stops  s2 ON s2.city = %(city)s AND s2.stop_id  = j.x2
    WHERE j.ride_mins > 0
    ORDER BY j.transfers, r1.route_short_name, r2.route_short_name,
             r3.route_short_name, j.ride_mins + j.change_mins,
             j.survival_lo DESC NULLS LAST
)
SELECT * FROM named
-- Drop the absurd detours. Anything more than twice the quickest journey is
-- not a travel option a passenger would weigh, however reliable it is.
WHERE total_mins <= 2 * (SELECT min(total_mins) FROM named)
-- Ranked on the lower bound, not the point estimate: a connection seen six
-- times that worked all six is not better than one measured all month, and
-- ordering on the headline figure is what put it on top.
ORDER BY total_mins, transfers, survival_lo DESC NULLS LAST
LIMIT %(limit)s
"""


@app.get("/api/journey")
def journey(city: str = "berlin", origin: str = "", dest: str = "",
            min_obs: int = 20, max_slack_min: int = 30, limit: int = 40,
            hour: int | None = None):
    """Journeys from one station to another, ranked by time, scored by survival.

    hour restricts the result to lines running at that time of day, each leg
    checked at the hour it would be boarded. Left out, the search ignores the
    clock, which lets a night bus pair outrank the lines that run in daylight.
    """
    if not origin or not dest:
        raise HTTPException(400, "origin and dest are required")
    if origin == dest:
        raise HTTPException(400, "origin and dest are the same station")
    if hour is not None and not 0 <= hour <= 23:
        raise HTTPException(400, "hour must be between 0 and 23")
    with db() as cur:
        cur.execute("SELECT to_regclass('public.transfer_survival') IS NOT NULL AS ok")
        if not cur.fetchone()["ok"]:
            raise HTTPException(
                503, "transfer_survival has not been built yet; run metrics/journey.sql")
        cur.execute(JOURNEY_SQL, dict(city=city, origin=origin, dest=dest,
                                      min_obs=min_obs, limit=limit,
                                      max_slack_s=max_slack_min * 60,
                                      hour=hour))
        rows = cur.fetchall()
    return {
        "origin": origin, "dest": dest, "city": city, "hour": hour,
        "journeys": rows,
        # Said once, here, so the UI can show it rather than imply precision
        # the number does not have.
        "note": ("Survival for a two-transfer journey is the product of its two "
                 "transfer probabilities and assumes they are independent, so it "
                 "is an upper bound. The figure after it is the lower end of the "
                 "95 percent Wilson interval, which is what the journeys are "
                 "ranked on: six transfers that all worked say less than two "
                 "hundred that mostly did. Journey time is scheduled in-vehicle time "
                 "plus, at each change, the walk and the timetabled wait for the "
                 "connecting vehicle."
                 + ("" if hour is None else
                    " Lines are filtered to those running at the chosen hour, but "
                    "survival is the all-day figure for each change, not that "
                    "hour's.")),
    }


# Columns whose value depends on the resolution the publisher states delays
# at. A median or a percentile taken over minute-rounded values is not the
# same measurement as one taken over per-second values, so these may not be
# compared between cities whose feeds disagree about resolution.
#
# Thresholded counts are deliberately absent. "More than five minutes late"
# survives rounding: a delay of 5:30 lands on 5:00 or 6:00 and only an exact
# 300 s boundary case changes side, which is an edge effect and not a bias.
# That is why the map metric is a threshold count and not a median.
RESOLUTION_SENSITIVE = ("median_delay_s", "p95_delay_s")


def _comparability(rows):
    """Which cross-city columns this data actually supports.

    The user study found that nobody reading two medians side by side
    inferred that they were measured at different resolutions, and the page
    gave them no reason to. The fix is not a longer caption. It is that the
    endpoint says so in the payload, so no client can render the comparison
    unqualified without ignoring a field.
    """
    res = {r["city"]: r.get("delay_resolution_s") for r in rows}
    known = {c: v for c, v in res.items() if v is not None}
    if len(known) < 2 or len(set(known.values())) == 1:
        return {col: {"comparable": True, "resolutions": res}
                for col in RESOLUTION_SENSITIVE}

    worst = max(known.values())
    detail = ", ".join(f"{c} to the nearest {v} s" for c, v in sorted(known.items()))
    return {col: {
        "comparable": False,
        "resolutions": res,
        "coarsest_s": worst,
        "reason": (f"These feeds do not state delay at the same resolution "
                   f"({detail}). Rounding removes variation below its own step, "
                   f"so a percentile over the coarser feed is pulled toward a "
                   f"multiple of {worst} s. The difference between these two "
                   f"numbers is at least partly a difference in publishing "
                   f"practice, and this data cannot separate the two."),
    } for col in RESOLUTION_SENSITIVE}


@app.get("/api/network")
def network():
    """Headline figures for every city, side by side.

    This is the comparison the whole schema exists to make: the same query
    over the same columns, answered for two feeds that share nothing but the
    GTFS spec. Any column where the two cities differ for reasons of
    publishing rather than of service is a finding, not a bug.

    Which is why the response is not a bare list. It carries, beside the
    figures, the resolution each publisher states delays at and an explicit
    verdict on which columns may be compared across cities. A caption can be
    skipped; a field that says comparable=false has to be handled.
    """
    with db() as cur:
        cur.execute("SELECT to_regclass('public.network_summary') IS NOT NULL AS ok")
        if not cur.fetchone()["ok"]:
            raise HTTPException(503, "Network punctuality has not been precomputed on "
                                 "this database yet (metrics/network_rollup.sql).")
        cur.execute("SELECT * FROM network_summary ORDER BY city")
        rows = cur.fetchall()
    return {"cities": rows, "comparability": _comparability(rows)}


# Sorting is user-supplied, so the column name cannot be. Whitelisted here and
# interpolated by name, never by value from the request.
LINE_SORTS = {
    "late": "pct_late_5min DESC NULLS LAST",
    "median": "median_delay_s DESC NULLS LAST",
    "p95": "p95_delay_s DESC NULLS LAST",
    "early": "pct_early_1min DESC NULLS LAST",
    "observations": "observations DESC",
    "name": "route_short_name",
}


@app.get("/api/lines")
def lines(city: str = "berlin", q: str = "", mode: int | None = None,
          min_obs: int = 200, sort: str = "late", limit: int = 60):
    """Per-line punctuality, filtered and sorted.

    min_obs defaults high on purpose. A line seen twenty times has a median
    delay, and printing it beside one seen fifty thousand times invites the
    reader to compare them. half_gap_s is the honest companion: the gap
    between the median of the line's first half of service days and its
    second. Large means the headline is one bad afternoon.
    """
    if sort not in LINE_SORTS:
        raise HTTPException(400, f"sort must be one of {', '.join(LINE_SORTS)}")
    with db() as cur:
        cur.execute("SELECT to_regclass('public.route_punctuality') IS NOT NULL AS ok")
        if not cur.fetchone()["ok"]:
            raise HTTPException(503, "Network punctuality has not been precomputed on "
                                 "this database yet (metrics/network_rollup.sql).")
        cur.execute(
            f"""
            SELECT * FROM route_punctuality
            WHERE city = %(city)s
              AND observations >= %(min_obs)s
              AND (%(q)s = '' OR route_short_name ILIKE %(like)s
                             OR route_long_name  ILIKE %(like)s)
              AND (%(mode)s::int IS NULL OR route_type = %(mode)s::int)
            ORDER BY {LINE_SORTS[sort]}
            LIMIT %(limit)s
            """,
            dict(city=city, q=q, like=f"%{q}%", mode=mode,
                 min_obs=min_obs, limit=limit),
        )
        return cur.fetchall()


@app.get("/api/line")
def line(city: str = "berlin", route_id: str = ""):
    """One line: its headline row and its day shape."""
    if not route_id:
        raise HTTPException(400, "route_id is required")
    with db() as cur:
        cur.execute("SELECT * FROM route_punctuality WHERE city = %s AND route_id = %s",
                    (city, route_id))
        row = cur.fetchone()
        if not row:
            raise HTTPException(404, "no punctuality recorded for that line")
        cur.execute("""
            SELECT hour_of_day, observations, median_delay_s, p95_delay_s, pct_late_5min
            FROM route_punctuality_hourly
            WHERE city = %s AND route_id = %s ORDER BY hour_of_day
        """, (city, route_id))
        return {"line": row, "hourly": cur.fetchall()}


@app.get("/api/delays")
def delays(city: str = "berlin"):
    """The delay distribution, bucketed in 60-second steps from -5 to +15 min.

    Bucket 0 is everything earlier than -5 min and bucket 21 everything later
    than +15 min, so the tails are visible as tails rather than dropped.
    """
    with db() as cur:
        cur.execute("SELECT to_regclass('public.delay_histogram') IS NOT NULL AS ok")
        if not cur.fetchone()["ok"]:
            raise HTTPException(503, "Network punctuality has not been precomputed on "
                                 "this database yet (metrics/network_rollup.sql).")
        cur.execute("""
            SELECT bucket, n,
                   CASE WHEN bucket = 0  THEN NULL ELSE -300 + (bucket - 1) * 60 END AS lo_s,
                   CASE WHEN bucket = 21 THEN NULL ELSE -300 + bucket * 60 END       AS hi_s
            FROM delay_histogram WHERE city = %s ORDER BY bucket
        """, (city,))
        return cur.fetchall()


# ---------------------------------------------------------------------------
# Map
#
# The viewport is a spatial predicate. Panning the map re-runs a bounding-box
# query against idx_stops_geom rather than filtering a list client-side, which
# is the only reason a 42,000-stop layer can be served from a 2 GB machine.
# ---------------------------------------------------------------------------

STATION_LOCATE_SQL = """
-- Where a station is, by name.
--
-- The journey search answers in station names: its changes come out of
-- transfer_survival as stop_name, because a passenger changes at a station
-- while the feed only knows platforms. To draw a journey on the map those
-- names have to become coordinates, which is this.
--
-- Centroid of the platforms -- the same read-time grouping /api/map/stops
-- does, so a station lands in the same pixel whichever endpoint put it there.
SELECT s.stop_name                                          AS station,
       round(ST_Y(ST_Centroid(ST_Collect(s.geom)))::numeric, 6) AS lat,
       round(ST_X(ST_Centroid(ST_Collect(s.geom)))::numeric, 6) AS lon,
       count(DISTINCT s.stop_id)                            AS platforms
FROM stops s
WHERE s.city = %(city)s
  AND s.stop_name = ANY(%(names)s)
GROUP BY s.stop_name
"""


@app.get("/api/stations/locate")
def stations_locate(city: str = "berlin", names: str = ""):
    """Coordinates for several station names at once, pipe-separated.

    One request rather than one per station: a journey has at most four of
    them -- origin, up to two changes, destination -- and all four are wanted
    at the same instant, when a journey is picked.

    Names that match nothing are simply absent from the reply. The caller
    already has the name and can draw the rest of the journey without them;
    failing the whole request because one station is unlocatable would lose
    the three that are.
    """
    wanted = [n for n in (names.split("|") if names else []) if n.strip()]
    if not wanted:
        return {"city": city, "stations": []}
    if len(wanted) > 20:
        raise HTTPException(400, "at most 20 names per request")
    with db() as cur:
        cur.execute(STATION_LOCATE_SQL, dict(city=city, names=wanted))
        rows = cur.fetchall()
    return {"city": city, "stations": rows}


MAP_STOPS_SQL = """
WITH in_view AS (
    -- && is the index-assisted bounding-box overlap operator. Written against
    -- the column directly, not through a CTE holding the envelope, so the
    -- planner can still reach the GiST index.
    SELECT st.city, st.stop_id, st.stop_name, st.geom
    FROM stops st
    WHERE st.city = %(city)s
      AND st.geom && ST_MakeEnvelope(%(w)s, %(s)s, %(e)s, %(n)s, 4326)
), agg AS (
    -- Platforms are folded into a station here, at read time. The stored key
    -- stays stop_id, so this grouping cannot orphan history the way a stored
    -- representative stop does.
    SELECT v.stop_name,
           ST_Centroid(ST_Collect(v.geom))  AS centre,
           count(DISTINCT v.stop_id)        AS platforms,
           sum(c.observations)              AS observations,
           count(DISTINCT c.service_day)    AS service_days,
           sum(c.sum_delay_s)               AS sum_delay_s,
           sum(c.n_late_5min)               AS n_late_5min,
           sum(c.n_late_1min)               AS n_late_1min,
           sum(c.n_early_1min)              AS n_early_1min
    FROM in_view v
    JOIN stop_day_counts c ON c.city = v.city AND c.stop_id = v.stop_id
    WHERE c.service_day >= current_date - %(days)s
    GROUP BY v.stop_name
    HAVING sum(c.observations) >= %(min_obs)s
)
SELECT stop_name                                   AS station,
       round(ST_Y(centre)::numeric, 6)             AS lat,
       round(ST_X(centre)::numeric, 6)             AS lon,
       platforms, observations, service_days,
       round(sum_delay_s / observations)::int      AS mean_delay_s,
       round(100.0 * n_late_5min / observations, 1) AS pct_late_5min,
       round(100.0 * n_late_1min / observations, 1) AS pct_late_1min,
       round(100.0 * n_early_1min / observations, 1) AS pct_early_1min
FROM agg
-- Busiest first, so a zoomed-out view that hits the cap shows the stations
-- that carry the most traffic rather than an arbitrary slice.
ORDER BY observations DESC
LIMIT %(limit)s
"""


@app.get("/api/map/stops")
def map_stops(city: str = "berlin", bbox: str = "",
              days: int = 30, min_obs: int = 50, limit: int = 3000):
    """Stations inside a bounding box, with punctuality.

    bbox is west,south,east,north in WGS84 degrees -- the map viewport,
    handed straight to ST_MakeEnvelope.

    days selects the window at request time rather than at build time. That is
    possible only because everything stored per stop is a count or a sum: the
    7-day view and the 30-day view are two different sums over the same rows,
    not two different tables.
    """
    with db() as cur:
        cur.execute("SELECT to_regclass('public.stop_day_counts') IS NOT NULL AS ok")
        if not cur.fetchone()["ok"]:
            raise HTTPException(503, "Per-stop punctuality has not been precomputed on "
                                 "this database yet (metrics/stop_counts.sql).")
        if not bbox:
            raise HTTPException(400, "bbox is required: west,south,east,north")
        try:
            w, s, e, n = (float(x) for x in bbox.split(","))
        except ValueError:
            raise HTTPException(400, "bbox must be four numbers: west,south,east,north")
        if not (-180 <= w < e <= 180 and -90 <= s < n <= 90):
            raise HTTPException(400, "bbox is not a valid west,south,east,north box")
        cur.execute(MAP_STOPS_SQL, dict(city=city, w=w, s=s, e=e, n=n,
                                        days=days, min_obs=min_obs,
                                        limit=max(1, min(limit, 8000))))
        rows = cur.fetchall()
    return {
        "city": city, "days": days, "min_obs": min_obs,
        "count": len(rows), "capped": len(rows) >= min(limit, 8000),
        "stations": rows,
    }


MAP_STATION_SQL = """
SELECT rg.route_short_name AS from_line, rg.route_type::int AS from_type,
       rr.route_short_name AS to_line,   rr.route_type::int AS to_type,
       sg.stop_name AS from_stop, sr.stop_name AS to_stop,
       ST_Y(sg.geom)::numeric(9,6) AS from_lat, ST_X(sg.geom)::numeric(9,6) AS from_lon,
       ST_Y(sr.geom)::numeric(9,6) AS to_lat,   ST_X(sr.geom)::numeric(9,6) AS to_lon,
       round(p.walk_m)::int AS walk_m, p.walk_seconds,
       v.evaluated, v.survival_pct, v.survival_lo_pct, v.avg_penalty_s
FROM transfer_pairs p
JOIN stops  sg ON sg.city = p.city AND sg.stop_id  = p.generating_stop_id
JOIN stops  sr ON sr.city = p.city AND sr.stop_id  = p.receiving_stop_id
JOIN routes rg ON rg.city = p.city AND rg.route_id = p.generating_route_id
JOIN routes rr ON rr.city = p.city AND rr.route_id = p.receiving_route_id
JOIN transfer_survival v
  ON  v.city = p.city
  AND v.generating_route_id = p.generating_route_id
  AND v.generating_stop_id  = p.generating_stop_id
  AND v.receiving_route_id  = p.receiving_route_id
  AND v.receiving_stop_id   = p.receiving_stop_id
  AND v.hour_of_day IS NULL
WHERE p.city = %(city)s
  AND sg.stop_name = %(station)s
  AND v.evaluated >= %(min_obs)s
-- Weakest first. A station's interesting fact is the connection that fails,
-- not the twenty that work.
ORDER BY v.survival_lo_pct ASC NULLS LAST, v.evaluated DESC
LIMIT %(limit)s
"""


@app.get("/api/map/station")
def map_station(city: str = "berlin", station: str = "",
                min_obs: int = 20, limit: int = 120):
    """Every measured transfer at one station, with both ends' coordinates.

    Drawn rather than tabulated, this is what the survival number actually
    describes: two stops, the walk between them, and how often the connection
    held. The walking distance is the PostGIS one the metric itself used.
    """
    if not station:
        raise HTTPException(400, "station is required")
    with db() as cur:
        cur.execute("SELECT to_regclass('public.transfer_survival') IS NOT NULL AS ok")
        if not cur.fetchone()["ok"]:
            raise HTTPException(503, "Transfer survival has not been precomputed on "
                                 "this database yet (metrics/transfer_rollup.sql).")
        cur.execute(MAP_STATION_SQL, dict(city=city, station=station,
                                          min_obs=min_obs,
                                          limit=max(1, min(limit, 500))))
        rows = cur.fetchall()
    return {"city": city, "station": station, "count": len(rows), "transfers": rows}


@app.get("/api/health")
def health():
    """Cheap liveness check.

    This used to count rows in v_observations, which joins every stop event to
    the schedule: seconds of work on a few million rows, and a 500 once it
    passed the statement timeout. ingestion_runs is small and answers the only
    question worth asking here, which is whether collection is alive.
    """
    with db() as cur:
        cur.execute("""
            SELECT city,
                   count(*)                       AS polls_24h,
                   count(*) FILTER (WHERE ok)     AS ok_24h,
                   max(started_at)::timestamp(0)  AS last_poll
            FROM ingestion_runs
            WHERE started_at > now() - interval '24 hours'
            GROUP BY city ORDER BY city
        """)
        return cur.fetchall()
