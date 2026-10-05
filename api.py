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
def stations(city: str = "berlin", q: str = Query("", min_length=0), limit: int = 20):
    """Stations matching a search string that actually host transfers.

    Grouped by name rather than stop_id: a passenger thinks in stations, while
    the feed thinks in platforms, and a big interchange is dozens of stop_ids.
    """
    with db() as cur:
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
