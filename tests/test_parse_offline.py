"""
Offline regression test for the scraper. Builds GTFS-RT FeedMessage objects in
memory, so it never touches the network.

Writes go to a TEMP table named stop_events, which shadows the real one for the
duration of the session, so running this cannot affect collected data.

Run:  python tests/test_parse_offline.py
"""

import os
import sys
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import psycopg2
from google.transit import gtfs_realtime_pb2

import scraper_db as s

BASE = datetime(2026, 9, 4, 12, 0, 0, tzinfo=timezone.utc)
FAILURES = []


def check(name, actual, expected):
    ok = actual == expected
    print(f"  {'PASS' if ok else 'FAIL'}  {name}: got {actual!r}, want {expected!r}")
    if not ok:
        FAILURES.append(name)


def build_feed():
    """One feed exercising every edge case the live feed actually contains."""
    feed = gtfs_realtime_pb2.FeedMessage()
    feed.header.gtfs_realtime_version = "2.0"
    feed.header.timestamp = int(BASE.timestamp())

    def add_trip(tid, route="R1"):
        e = feed.entity.add()
        e.id = tid
        tu = e.trip_update
        tu.trip.trip_id = tid
        tu.trip.route_id = route
        tu.trip.start_date = "20260904"
        return tu

    # trip A: the core bug. one stop reports a delay, one omits it but still
    # sends an absolute time. The omitted one must land as NULL, not 0.
    tu = add_trip("A")
    u = tu.stop_time_update.add()
    u.stop_id, u.stop_sequence = "S1", 1
    u.arrival.delay = 120
    u.arrival.time = int((BASE + timedelta(minutes=2)).timestamp())

    u = tu.stop_time_update.add()
    u.stop_id, u.stop_sequence = "S2", 2
    u.arrival.time = int((BASE + timedelta(minutes=5)).timestamp())  # no delay

    # a genuinely on-time stop: delay explicitly 0, must stay 0 (not NULL)
    u = tu.stop_time_update.add()
    u.stop_id, u.stop_sequence = "S3", 3
    u.arrival.delay = 0
    u.arrival.time = int((BASE + timedelta(minutes=8)).timestamp())

    # trip B: a cancelled stop, and a stop with no stop_sequence at all
    tu = add_trip("B")
    u = tu.stop_time_update.add()
    u.stop_id, u.stop_sequence = "S1", 1
    u.schedule_relationship = gtfs_realtime_pb2.TripUpdate.StopTimeUpdate.SKIPPED
    u.arrival.time = int((BASE + timedelta(minutes=1)).timestamp())

    u = tu.stop_time_update.add()
    u.stop_id = "S9"  # stop_sequence deliberately unset
    u.arrival.time = int((BASE + timedelta(minutes=3)).timestamp())

    # trip C: a loop route touching S1 twice at different sequences. Both
    # visits must survive; the old dedup key collapsed them into one row.
    tu = add_trip("C")
    for seq, mins in ((1, 4), (7, 40)):
        u = tu.stop_time_update.add()
        u.stop_id, u.stop_sequence = "S1", seq
        u.arrival.delay = seq * 10
        u.arrival.time = int((BASE + timedelta(minutes=mins)).timestamp())

    # trip G: cancelled at TRIP level while its stops still say SCHEDULED.
    # This is exactly how VBB signals a cancellation, and reading only the
    # stop-level flag would record it as a normal operated trip.
    tu = add_trip("G")
    tu.trip.schedule_relationship = gtfs_realtime_pb2.TripDescriptor.CANCELED
    u = tu.stop_time_update.add()
    u.stop_id, u.stop_sequence = "S4", 1
    u.arrival.delay = 45
    u.arrival.time = int((BASE + timedelta(minutes=9)).timestamp())

    # trip D: far-future schedule echo, well beyond HORIZON_MINUTES
    tu = add_trip("D")
    u = tu.stop_time_update.add()
    u.stop_id, u.stop_sequence = "S5", 1
    u.arrival.delay = 0
    u.arrival.time = int((BASE + timedelta(hours=6)).timestamp())

    # trip E: stop_sequence 0. It is a real value, not "missing".
    tu = add_trip("E")
    u = tu.stop_time_update.add()
    u.stop_id, u.stop_sequence = "S7", 0
    u.arrival.delay = 30
    u.arrival.time = int((BASE + timedelta(minutes=6)).timestamp())

    # trip F: the same (trip, stop, sequence) twice in ONE feed. Postgres
    # aborts a multi-row INSERT that hits the same conflict key twice, so
    # write_to_db must collapse these before sending them.
    tu = add_trip("F")
    for delay in (10, 99):
        u = tu.stop_time_update.add()
        u.stop_id, u.stop_sequence = "S8", 1
        u.arrival.delay = delay
        u.arrival.time = int((BASE + timedelta(minutes=7)).timestamp())

    return feed


def main():
    print(f"HORIZON_MINUTES = {s.HORIZON_MINUTES}   cities: {sorted(s.CITIES)}\n")
    rows, ts = s.parse_feed(build_feed(), 'berlin')
    by = {(r[1], r[3], r[4]): r for r in rows}  # trip, stop, sequence

    print("parse_feed:")
    check("feed timestamp parsed", ts, BASE)
    check("delay reported -> kept", by[("A", "S1", 1)][6], 120)
    check("delay ABSENT -> NULL not 0", by[("A", "S2", 2)][6], None)
    check("delay explicitly 0 -> 0", by[("A", "S3", 3)][6], 0)
    check("SKIPPED stop flagged", by[("B", "S1", 1)][10], 1)
    check("missing stop_sequence -> NULL", by[("B", "S9", None)][4], None)
    check("loop route: first visit kept", by[("C", "S1", 1)][6], 10)
    check("loop route: second visit kept", by[("C", "S1", 7)][6], 70)
    check("stop_sequence 0 preserved", by[("E", "S7", 0)][4], 0)
    check("far-future row dropped", ("D", "S5", 1) in by, False)
    check("trip-level CANCELED captured", by[("G", "S4", 1)][11], 3)
    check("normal trip marked SCHEDULED", by[("A", "S1", 1)][11], 0)

    print("\nwrite_to_db (TEMP table, real data untouched):")
    conn = psycopg2.connect(s.DB_URL)
    cur = conn.cursor()
    cur.execute("CREATE TEMP TABLE stop_events "
                "(LIKE public.stop_events INCLUDING ALL) ON COMMIT PRESERVE ROWS")
    conn.commit()

    written = s.write_to_db(conn, rows)
    check("intra-feed duplicate collapsed", written, len(rows) - 1)

    cur.execute("SELECT COUNT(*) FROM pg_temp.stop_events")
    check("rows landed in temp table", cur.fetchone()[0], written)

    cur.execute("SELECT arrival_delay FROM pg_temp.stop_events "
                "WHERE trip_id='F' AND stop_id='S8'")
    check("duplicate resolved to LAST value", cur.fetchone()[0], 99)

    cur.execute("SELECT COUNT(*) FROM pg_temp.stop_events "
                "WHERE trip_id='C' AND stop_id='S1'")
    check("both loop visits stored", cur.fetchone()[0], 2)

    cur.execute("SELECT trip_schedule_relationship FROM pg_temp.stop_events "
                "WHERE trip_id='G'")
    check("cancelled trip stored with flag", cur.fetchone()[0], 3)

    # re-running the same feed must be idempotent, not duplicating rows
    s.write_to_db(conn, rows)
    cur.execute("SELECT COUNT(*) FROM pg_temp.stop_events")
    check("re-ingest is idempotent", cur.fetchone()[0], written)

    cur.execute("SELECT COUNT(*) FROM public.stop_events "
                "WHERE trip_id IN ('A','B','C','D','E','F')")
    check("real table untouched", cur.fetchone()[0], 0)

    conn.close()
    print(f"\n{'ALL PASS' if not FAILURES else 'FAILED: ' + ', '.join(FAILURES)}")
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
