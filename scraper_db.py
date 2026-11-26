"""
GTFS-RT scraper. One implementation, both cities.

    python scraper_db.py --city berlin
    python scraper_db.py --city amsterdam

Both publishers emit standard GTFS-RT protobuf, so the parser is shared. What
differs per city is the feed URL, the poll interval, and whether the feed needs
filtering down to the operator we actually loaded static data for.

Install:
    pip install gtfs-realtime-bindings requests psycopg2-binary
"""

import argparse
import time
import requests
import psycopg2
from psycopg2.extras import execute_values
from datetime import datetime, timedelta, timezone
from google.transit import gtfs_realtime_pb2

from config import DB_URL, USER_AGENT  # noqa: E402

CITIES = {
    "berlin": {
        "feed_url": "https://production.gtfsrt.vbb.de/data",
        "poll_interval": 30,
        # VBB publishes only the region we loaded, so nothing to filter out.
        "filter_to_loaded_routes": False,
    },
    "amsterdam": {
        # OVapi publishes the entire Netherlands in one feed. We loaded only
        # GVB (Amsterdam's city operator), so everything else must be dropped
        # at ingest or stop_events fills with trips that can never join to any
        # static row.
        "feed_url": "https://gtfs.ovapi.nl/nl/tripUpdates.pb",
        # 150 s, not 30. OVapi began returning HTTP 429 on 22 November 2026 and
        # from the 23rd rejected almost exactly two polls in three: 1,401 of
        # 2,101 a day, with the 700 that got through spaced ~123 s apart. That
        # is a publisher limit of roughly one request every two minutes, and it
        # appeared without any change on this side -- the daily poll count had
        # fallen, not risen. Polling at 150 s therefore collects the same data
        # the feed was already willing to give while making ~1,400 fewer
        # rejected requests a day against someone else's free service. The cost
        # is recorded honestly: a longer interval means fewer chances to catch
        # a stop after its vehicle has passed, so Amsterdam observation
        # completeness is lower from 22 November onward than before it.
        "poll_interval": 150,
        "filter_to_loaded_routes": True,
    },
}

# The feed republishes each trip's whole remaining schedule, a median of ~12h
# and up to ~24h ahead for Berlin. Rows that far out are schedule echoes
# carrying no reliability signal, and re-upserting them every poll costs ~4x
# the write volume for nothing. A stop always enters the horizon before its
# vehicle reaches it, so nothing is lost while the scraper runs continuously.
HORIZON_MINUTES = 60

# How often to re-read the set of route_ids we hold static data for. Feed
# republishes reassign identifiers, so a set cached for the process lifetime
# would slowly stop matching.
ROUTE_REFRESH_POLLS = 120

# The adaptive poll interval never grows past this, so a publisher that returns
# 429 indefinitely degrades the feed rather than silently switching it off.
MAX_POLL_INTERVAL = 600

INSERT_SQL = """
    INSERT INTO stop_events
        (city, trip_id, route_id, stop_id, stop_sequence,
         start_date, arrival_delay, departure_delay,
         arrival_time, departure_time, schedule_relationship,
         trip_schedule_relationship, recorded_at)
    VALUES %s
    ON CONFLICT (city, start_date, trip_id, stop_id, stop_sequence)
    DO UPDATE SET
        arrival_delay         = EXCLUDED.arrival_delay,
        departure_delay       = EXCLUDED.departure_delay,
        arrival_time          = EXCLUDED.arrival_time,
        departure_time        = EXCLUDED.departure_time,
        schedule_relationship = EXCLUDED.schedule_relationship,
        trip_schedule_relationship = EXCLUDED.trip_schedule_relationship,
        recorded_at           = EXCLUDED.recorded_at
"""

LOG_RUN_SQL = """
    INSERT INTO ingestion_runs
        (city, started_at, finished_at, feed_timestamp, http_status, ok, error,
         entity_count, rows_parsed, rows_written, fetch_ms, parse_ms, write_ms)
    VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)
"""


def fetch_feed(cfg):
    resp = requests.get(cfg["feed_url"], timeout=60, headers={
        "User-Agent": USER_AGENT
    })
    resp.raise_for_status()
    feed = gtfs_realtime_pb2.FeedMessage()
    feed.ParseFromString(resp.content)
    return feed


def load_route_filter(conn, city):
    cur = conn.cursor()
    cur.execute("SELECT route_id FROM routes WHERE city = %s", (city,))
    routes = {r[0] for r in cur.fetchall()}
    cur.close()
    return routes


def parse_feed(feed, city, route_filter=None):
    """Extract rows from the feed.

    route_filter, when given, is the set of route_ids we hold static data for;
    trips on any other route are dropped.
    """
    recorded_at = datetime.fromtimestamp(feed.header.timestamp, tz=timezone.utc)
    horizon_cutoff = (
        recorded_at + timedelta(minutes=HORIZON_MINUTES)
        if HORIZON_MINUTES is not None else None
    )
    rows = []

    for entity in feed.entity:
        if not entity.HasField("trip_update"):
            continue

        tu = entity.trip_update
        trip_id = tu.trip.trip_id
        route_id = tu.trip.route_id or None
        start_date = tu.trip.start_date or None
        # Cancellation is signalled here, not on the stops, by at least one of
        # these publishers: VBB marks the trip CANCELED while leaving every
        # stop_time_update SCHEDULED. Reading only the stop-level flag records
        # cancelled trips as though they operated.
        trip_sr = tu.trip.schedule_relationship

        if route_filter is not None and route_id not in route_filter:
            continue

        for stu in tu.stop_time_update:
            arr_delay = arr_time = dep_delay = dep_time = None

            # NOTE: protobuf scalar fields return 0 when unset, so HasField is
            # mandatory here. VBB omits `delay` on ~75% of stop_time_updates
            # (OVapi on ~31%) while still sending an absolute `time`; reading
            # .delay directly would record those as "0 seconds late" and
            # fabricate on-time performance. Absent delay is stored as NULL and
            # recovered later by joining the absolute time to static stop_times.
            if stu.HasField("arrival"):
                if stu.arrival.HasField("delay"):
                    arr_delay = stu.arrival.delay
                if stu.arrival.HasField("time") and stu.arrival.time > 0:
                    arr_time = datetime.fromtimestamp(stu.arrival.time, tz=timezone.utc)

            if stu.HasField("departure"):
                if stu.departure.HasField("delay"):
                    dep_delay = stu.departure.delay
                if stu.departure.HasField("time") and stu.departure.time > 0:
                    dep_time = datetime.fromtimestamp(stu.departure.time, tz=timezone.utc)

            # Drop far-future schedule echoes. Rows already in the past always
            # satisfy this, so observations are never dropped. Rows with no
            # timestamp at all are kept.
            if horizon_cutoff is not None:
                ref = arr_time or dep_time
                if ref is not None and ref > horizon_cutoff:
                    continue

            rows.append((
                city, trip_id, route_id, stu.stop_id,
                stu.stop_sequence if stu.HasField("stop_sequence") else None,
                start_date, arr_delay, dep_delay, arr_time, dep_time,
                # 0=SCHEDULED, 1=SKIPPED, 2=NO_DATA — SKIPPED stops are
                # cancellations, not observations, and must be excluded from
                # reliability metrics rather than counted as on-time.
                stu.schedule_relationship,
                trip_sr,
                recorded_at,
            ))

    return rows, recorded_at


def write_to_db(conn, rows):
    """Batch insert with dedup via ON CONFLICT.

    execute_values folds the batch into one multi-row INSERT. psycopg2's
    executemany issues a round-trip per row and manages ~4k rows/s, which is
    ~35s for a full VBB feed — longer than the poll interval, so the scraper
    falls permanently behind. This runs ~4x faster.

    A feed can also contain the same (trip, stop, sequence) twice; Postgres
    rejects a multi-row INSERT that hits the same conflict key twice in one
    statement, so the batch is de-duplicated in Python first, keeping the last
    occurrence.
    """
    deduped = {}
    for r in rows:
        # key mirrors uq_stop_events_dedup
        deduped[(r[0], r[5], r[1], r[3], r[4])] = r

    cur = conn.cursor()
    batch = list(deduped.values())
    page = 5000
    for i in range(0, len(batch), page):
        execute_values(cur, INSERT_SQL, batch[i:i + page], page_size=page)
    conn.commit()
    cur.close()
    return len(batch)


def log_run(conn, city, **kw):
    """Record every poll, successful or not.

    Gaps here are the only way to distinguish "no vehicle was late" from "the
    scraper was down", which the data quality scorecard depends on. Logging
    must never take the scraper down, so failures are swallowed.
    """
    try:
        cur = conn.cursor()
        cur.execute(LOG_RUN_SQL, (
            city, kw.get("started_at"), kw.get("finished_at"),
            kw.get("feed_timestamp"), kw.get("http_status"), kw.get("ok"),
            kw.get("error"), kw.get("entity_count"), kw.get("rows_parsed"),
            kw.get("rows_written"), kw.get("fetch_ms"), kw.get("parse_ms"),
            kw.get("write_ms"),
        ))
        conn.commit()
        cur.close()
    except Exception as e:
        print(f"[LOG ERROR] {e}")
        try:
            conn.rollback()
        except Exception:
            pass


def main():
    ap = argparse.ArgumentParser()
    # Defaults to berlin so the original single-city unit (transit-scraper.service,
    # which passes no flag) keeps working. The templated transit-scraper@.service
    # always passes --city explicitly.
    ap.add_argument("--city", default="berlin", choices=sorted(CITIES))
    ap.add_argument("--db", default=DB_URL)
    args = ap.parse_args()

    city = args.city
    cfg = CITIES[city]
    interval = cfg["poll_interval"]

    print("=" * 60)
    print(f"GTFS-RT scraper → PostgreSQL   city={city}")
    print(f"Feed: {cfg['feed_url']}")
    print(f"Poll: every {interval}s   horizon: {HORIZON_MINUTES} min")
    print("=" * 60, flush=True)

    conn = psycopg2.connect(args.db)

    route_filter = None
    if cfg["filter_to_loaded_routes"]:
        route_filter = load_route_filter(conn, city)
        print(f"Filtering to {len(route_filter):,} loaded routes", flush=True)
        if not route_filter:
            print("[WARN] no routes loaded for this city — every row will be "
                  "dropped. Run load_gtfs.py first.", flush=True)

    consecutive_errors = 0
    consecutive_ok = 0
    polls = 0
    while True:
        started_at = datetime.now(timezone.utc)
        t0 = time.monotonic()
        try:
            feed = fetch_feed(cfg)
            t1 = time.monotonic()
            rows, ts = parse_feed(feed, city, route_filter)
            t2 = time.monotonic()
            written = write_to_db(conn, rows)
            t3 = time.monotonic()

            log_run(conn, city,
                    started_at=started_at, finished_at=datetime.now(timezone.utc),
                    feed_timestamp=ts, http_status=200, ok=True, error=None,
                    entity_count=len(feed.entity),
                    rows_parsed=len(rows), rows_written=written,
                    fetch_ms=int((t1 - t0) * 1000),
                    parse_ms=int((t2 - t1) * 1000),
                    write_ms=int((t3 - t2) * 1000))

            late = sum(1 for r in rows if r[6] is not None and r[6] > 60)
            no_delay = sum(1 for r in rows if r[6] is None)
            print(f"[{ts.strftime('%H:%M:%S')}] "
                  f"trips={len(feed.entity):,} | rows={len(rows):,} | "
                  f"written={written:,} | late>1min={late:,} | "
                  f"no_delay={no_delay:,} | {t3 - t0:.1f}s ✓", flush=True)
            consecutive_errors = 0
            consecutive_ok += 1

            # Come back down slowly once the feed is accepting polls again, so
            # that one 429 does not slow the scraper permanently. One step per
            # 100 clean polls, never below the configured base.
            if consecutive_ok % 100 == 0 and interval > cfg["poll_interval"]:
                interval = max(cfg["poll_interval"], int(interval * 0.8))
                print(f"[RECOVERED] interval back to {interval}s", flush=True)

            polls += 1
            if route_filter is not None and polls % ROUTE_REFRESH_POLLS == 0:
                route_filter = load_route_filter(conn, city)

        except requests.exceptions.RequestException as e:
            consecutive_errors += 1
            consecutive_ok = 0
            resp = getattr(e, "response", None)
            status = getattr(resp, "status_code", None)

            if status == 429:
                # Rate limiting is not a transient failure, and retrying sooner
                # is the wrong response to it: the publisher is saying the
                # interval itself is too short. A short backoff that resets on
                # the next success is what pinned this scraper at exactly one
                # accepted poll in three for four days. Raise the interval
                # instead, honour Retry-After where the server sends one, and
                # let it settle at a rate the feed accepts.
                retry_after = None
                try:
                    retry_after = int((resp.headers or {}).get("Retry-After", ""))
                except (TypeError, ValueError, AttributeError):
                    pass
                interval = min(max(interval * 2, retry_after or 0),
                               MAX_POLL_INTERVAL)
                backoff = retry_after or interval
                print(f"[RATE LIMITED] interval now {interval}s "
                      f"\u2014 next poll in {backoff}s", flush=True)
            else:
                backoff = min(interval * consecutive_errors, 300)
                print(f"[NET ERROR] {e} \u2014 retrying in {backoff}s", flush=True)

            log_run(conn, city, started_at=started_at,
                    finished_at=datetime.now(timezone.utc),
                    http_status=status, ok=False, error=str(e)[:500])
            time.sleep(backoff)
            continue

        except psycopg2.Error as e:
            print(f"[DB ERROR] {e}", flush=True)
            try:
                conn.rollback()
            except Exception:
                pass
            try:
                conn.close()
            except Exception:
                pass
            try:
                conn = psycopg2.connect(args.db)
                print("[DB] Reconnected", flush=True)
            except Exception as e2:
                print(f"[DB] Reconnect failed: {e2}", flush=True)

        except Exception as e:
            log_run(conn, city, started_at=started_at,
                    finished_at=datetime.now(timezone.utc),
                    ok=False, error=str(e)[:500])
            print(f"[ERROR] {e}", flush=True)

        time.sleep(interval)


if __name__ == "__main__":
    main()
